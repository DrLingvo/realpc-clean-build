#!/usr/bin/env python3
"""Render a coherent Strong-real PVE main section without touching snapshots."""
__version__ = "1.9.0"  # bump on every change to this script
import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import shlex
import subprocess

HERE = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location("disk_identity", HERE / "disk_identity.py")
DISK = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(DISK)
SPEC = importlib.util.spec_from_file_location("smbios_tables", HERE / "smbios_tables.py")
SMBIOS = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(SMBIOS)
BAD_OUIS = {"52:54:00", "BC:24:11"}
BAD_ARGS = ("virtio", "spice", "qemu-xhci", "pvpanic", "pcie-pci-bridge")


def split_main(text):
    lines = text.splitlines(keepends=True)
    end = next((i for i, line in enumerate(lines) if line.startswith("[")), len(lines))
    return lines[:end], lines[end:]


def values(main):
    result = {}
    for line in main:
        match = re.match(r"^([A-Za-z0-9]+):\s*(.*?)\s*$", line)
        if match:
            result[match.group(1)] = match.group(2)
    return result


def is_hard_disk(key, value):
    """Select real disks, not empty/ISO CD-ROMs with no disk identity size."""
    if not re.fullmatch(r"(?:sata|scsi|virtio)\d+", key):
        return False
    return not any(part.strip().lower() == "media=cdrom"
                   for part in value.split(",")[1:])


def volume_size(value):
    """Read exact virtual bytes from PVE metadata, even for inactive LVM-thin."""
    volume = value.split(",", 1)[0]
    storage, separator, _ = volume.partition(":")
    if not separator or not storage:
        raise ValueError(f"invalid PVE volume ID: {volume}")
    listing = subprocess.run(["pvesm", "list", storage], check=True, text=True,
                             capture_output=True).stdout
    matches = []
    for line in listing.splitlines():
        fields = line.split()
        if fields and fields[0] == volume:
            matches.append(fields)
    if len(matches) != 1 or len(matches[0]) < 4:
        raise ValueError(f"pvesm list did not return exactly one sized entry for {volume}")
    raw = matches[0][3]
    if not re.fullmatch(r"[0-9]+", raw):
        raise ValueError(f"pvesm list has no exact integer byte size for {volume}: {raw!r}")
    size = int(raw)
    if size <= 0:
        raise ValueError(f"pvesm list returned a non-positive byte size for {volume}: {size}")
    return size


def collect_sizes(main):
    result = {}
    for key, value in values(main).items():
        if is_hard_disk(key, value):
            result[key] = volume_size(value)
    return result


def disk_volid(value):
    return value.split(",")[0].strip()


def resize_disks_up(main, vmid=None, run=subprocess.run):
    """Grow each file-based disk up to the nearest real SSD capacity so its reported size
    matches a genuine SKU. Grow-only (safe); block storage (LVM-thin/ZFS) cannot hold an
    exact SKU byte size, so it is rejected with guidance. Returns a list of (key, old, new)."""
    resized = []
    for key, value in values(main).items():
        if not is_hard_disk(key, value):
            continue
        size = volume_size(value)
        if any(sku["bytes"] == size for sku in DISK.SKUS):
            continue  # already an exact real SKU size
        target = DISK.nearest_sku_up(size)
        if target is None:
            raise ValueError(
                f"{key}: size {size} exceeds the largest known SKU; add a larger SKU")
        volid = disk_volid(value)
        path = run(["pvesm", "path", volid], check=True, text=True,
                   capture_output=True).stdout.strip()
        if not path or not os.path.isfile(path):
            raise ValueError(
                f"{key}: {volid} is on block storage ({path or 'no path'}); exact real-disk "
                f"sizing needs file-based storage (dir/nfs, raw/qcow2). Move the disk or "
                f"create it at an exact SKU size.")
        run(["qemu-img", "resize", path, str(target)], check=True, text=True,
            capture_output=True)
        actual = volume_size(value)
        if actual != target:
            raise ValueError(
                f"{key}: resize did not reach the exact SKU size (got {actual}, "
                f"wanted {target})")
        resized.append((key, size, target))
    if resized and vmid is not None:
        run(["qm", "rescan", "--vmid", str(vmid)], check=False)
    return resized


def put(main, key, value):
    main[:] = [line for line in main if not line.startswith(key + ":")]
    if value is not None:
        main.append(f"{key}: {value}\n")


# Realistic DIMM capacities (MiB), largest first. A VM's RAM is modeled as 1-8 identical
# DIMMs of one of these sizes so the SMBIOS memory reads like a real machine, rather than
# demanding a fixed 16 GiB module that most VMs are not a multiple of.
DIMM_SIZES_MB = (32768, 16384, 8192, 4096, 2048, 1024)


def choose_dimm_mb(memory_mb):
    """Pick a realistic DIMM size (MiB) dividing memory_mb into 1-8 identical modules.

    Prefer the largest size needing at most 4 modules (a typical desktop), then at most 8.
    Returns None if the memory cannot be expressed as whole realistic DIMMs.
    """
    if memory_mb <= 0:
        return None
    for max_count in (4, 8):
        for size in DIMM_SIZES_MB:
            if memory_mb % size == 0 and 1 <= memory_mb // size <= max_count:
                return size
    return None


def render(text, profile, sizes, acpi_dir, fragment_args="", allow_inexact=False):
    main, snapshots = split_main(text)
    current = values(main)
    summary = profile["summary"]
    if summary["cpu_source"] != "host":
        raise ValueError("configvm accepts only a Strong-real host profile")
    cpu_arg = re.search(r'-smbios type=4,.*?version="([^"]+)"', profile["args"])
    if not cpu_arg or cpu_arg.group(1) != summary["cpu"]:
        raise ValueError("SMBIOS type 4 does not match the host CPU profile")
    topology = summary.get("topology")
    if not topology or any(not isinstance(topology.get(key), int) or topology[key] < 1
                           for key in ("sockets", "cores", "threads")):
        raise ValueError("Strong-real profile requires observed host topology")
    if not current.get("net0"):
        raise ValueError("net0 is required so the generated coherent MAC can be applied")
    try:
        memory_mb = int(current["memory"])
    except (KeyError, ValueError) as exc:
        raise ValueError("the VM memory setting is required") from exc
    module_mb = choose_dimm_mb(memory_mb)
    if module_mb is None:
        raise ValueError(f"VM memory {memory_mb} MiB cannot be modeled as 1-8 identical real "
                         "DIMMs; use a standard amount (a multiple of 1024 MiB that fits in up "
                         "to 8 DIMMs of 1/2/4/8/16/32 GB)")

    # net0 is exempt: its MAC is regenerated from the profile a few lines below, so a
    # stock Proxmox/QEMU OUI there is expected and gets overwritten. Other interfaces are
    # left untouched, so a bad OUI on them is a real leak and must fail closed.
    for key, value in current.items():
        if re.fullmatch(r"net\d+", key) and key != "net0":
            mac = re.search(r"\b([0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){5})\b", value)
            if mac and mac.group(1).upper()[:8] in BAD_OUIS:
                raise ValueError(f"{key} uses a Proxmox/QEMU OUI: {mac.group(1)}")
    if summary["mac"].upper()[:8] in BAD_OUIS:
        raise ValueError(f"profile MAC uses a Proxmox/QEMU OUI: {summary['mac']}")
    # Proxmox net syntax is "<model>=<MAC>,bridge=...": the MAC is the model's value, not a
    # separate "mac=" key (that fails the net schema). Replace the model/MAC token and keep
    # the rest (bridge, firewall, ...).
    net = [item for item in current["net0"].split(",") if not item.startswith("mac=")]
    net[0] = "e1000e=" + summary["mac"]
    put(main, "net0", ",".join(net))

    disk_args = []
    disks = sorted((key for key, value in current.items() if is_hard_disk(key, value)),
                   key=lambda key: (int(re.search(r"\d+", key).group()), key))
    for old_key in disks:
        index = re.search(r"\d+", old_key).group()
        key = "sata" + index
        if key != old_key and key in current:
            raise ValueError(f"cannot convert {old_key}: {key} already exists")
        if old_key not in sizes:
            raise ValueError(f"exact byte size is required for {old_key}")
        identity = DISK.disk_identity(summary.get("vmid", current.get("vmid", "vm")), key,
                                      sizes[old_key], allow_inexact=allow_inexact)
        value = current[old_key]
        put(main, old_key, None)
        put(main, key, value)
        for prop, value in DISK.qemu_properties(identity):
            disk_args.append("-set " + shlex.quote(f"device.{key}.{prop}={value}"))

    put(main, "machine", "q35")
    put(main, "bios", "ovmf")
    put(main, "localtime", "1")
    put(main, "tablet", "0")
    put(main, "agent", "0")
    put(main, "balloon", "0")
    put(main, "cpu", "host")
    put(main, "sockets", str(topology["sockets"]))
    put(main, "cores", str(topology["cores"]))
    # Proxmox has no per-core "threads" config key; setting it makes qm reject the config.
    # Present sockets x cores; SMT is not expressible in a native Proxmox VM config.
    put(main, "threads", None)
    put(main, "vcpus", None)
    put(main, "scsihw", None)
    put(main, "smbios1", "uuid=" + summary["uuid"])
    if not any(re.match(r"hostpci\d+:", line) and "00:02.0" in line for line in main):
        put(main, "vga", "std")

    # QEMU's q35 default is fixed at 16 GiB per SMBIOS DIMM. Pass the size selected above so
    # type 16/type 17 describe the same number of modules as this VM's memory configuration.
    args, type17_count = re.subn(
        r"(-smbios type=17,)", rf"\g<1>size={module_mb},", profile["args"])
    if type17_count != 1:
        raise ValueError("Strong-real profile requires exactly one SMBIOS type 17 template")
    for path in summary.get("smbios_files", []):
        args += " -smbios file=" + shlex.quote(path)
    # QEMU builds type 16/17/19 but never type 20 (Memory Device Mapped Address), so Windows
    # leaves Win32_MemoryDevice empty and al-khaser flags it. Inject one type 20 per modeled
    # DIMM, pointing at QEMU's own type 17/19 handles, so the class is populated.
    for path in SMBIOS.write_memory_mapped_records(acpi_dir, memory_mb // module_mb, module_mb):
        args += " -smbios file=" + shlex.quote(path)
    if summary["host_vendor"] == "intel":
        args += " -device host-sensors"
    args += " " + " ".join(disk_args)
    # Present the host's true SMT topology. Proxmox's own -smp (built from cores/sockets) uses
    # threads=1, so the guest sees sockets*cores logical CPUs and the CPU brand string's expected
    # thread count (e.g. i7-10700T => 16) no longer matches hardware_concurrency (vmaware
    # INTEL_THREAD_MISMATCH). Append an -smp carrying the real threads-per-core: QEMU takes the
    # last -smp on the command line and Proxmox appends args: verbatim at the very end, so this
    # overrides the native one. SMBIOS type 4 then auto-reports the matching core/thread counts.
    # maxcpus must equal the topology product: QEMU merges repeated -smp options field by
    # field, so Proxmox's own maxcpus (= sockets*cores, threads=1) would otherwise stay and
    # conflict with the product once threads>1 ("Invalid CPU topology ... != maxcpus").
    total_cpus = topology["sockets"] * topology["cores"] * topology["threads"]
    args += (f" -smp {total_cpus},sockets={topology['sockets']},"
             f"cores={topology['cores']},threads={topology['threads']},maxcpus={total_cpus}")
    # Only our SSDT is injected. WSMT is provided (once) by the patched OVMF firmware; injecting a
    # second copy via -acpitable produced a duplicate WSMT signature that fingerprinting flags.
    args = f"-acpitable file={acpi_dir}/ssdt.aml " + args
    if fragment_args:
        args += " " + fragment_args.strip()
    lowered = args.lower()
    for marker in BAD_ARGS:
        if marker in lowered:
            raise ValueError(f"forbidden virtual device in args: {marker}")
    put(main, "args", args)
    return "".join(main + snapshots)


def main_cli():
    print(f"vm-config.py version {__version__}", flush=True)
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", required=True)
    parser.add_argument("--profile")
    parser.add_argument("--sizes", help="JSON disk byte sizes; default queries PVE storage")
    parser.add_argument("--acpi-dir")
    parser.add_argument("--fragment-args", default="")
    parser.add_argument("--out")
    parser.add_argument("--vmid", help="VM id; used by --resize-up to rescan PVE after resize")
    parser.add_argument("--resize-up", action="store_true",
                        help="grow file-based disks up to the nearest real SSD size, then exit")
    parser.add_argument("--skip-disk-size", action="store_true",
                        help="do not require an exact real-SSD disk size; use the nearest SKU's "
                             "identity instead (TESTING ONLY: capacity will not match the model)")
    args = parser.parse_args()
    text = Path(args.config).read_text()
    main, _ = split_main(text)
    if args.resize_up:
        for key, old, new in resize_disks_up(main, vmid=args.vmid):
            print(f"resized {key}: {old} -> {new} bytes")
        return
    missing = [name for name in ("profile", "acpi_dir", "out") if getattr(args, name) is None]
    if missing:
        parser.error("arguments required unless --resize-up: "
                     + ", ".join("--" + name.replace("_", "-") for name in missing))
    sizes = json.loads(Path(args.sizes).read_text()) if args.sizes else collect_sizes(main)
    profile = json.loads(Path(args.profile).read_text())
    SMBIOS.write_profile_records(profile, Path(args.profile).parent)
    result = render(text, profile, sizes, args.acpi_dir, args.fragment_args,
                    allow_inexact=args.skip_disk_size)
    Path(args.out).write_text(result)


if __name__ == "__main__":
    main_cli()
