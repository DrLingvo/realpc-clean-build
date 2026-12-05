#!/usr/bin/env python3
"""Generate a consistent, randomized hardware profile for the VM.

Everyone who uses the stock defaults shares one fingerprint (same board, memory, serials).
This produces a *self-consistent* random profile — the socket, memory type, speed, voltage,
form factor, CPU, board, BIOS vendor and serials all agree with one real platform — so a VM
does not stand out either by matching the crowd or by mixing incompatible parts (the DDR3-on-
LGA1700 kind of tell).

Two outputs, because the SMBIOS story is split across build time and run time:
  * profile.env  — values compiled into QEMU (memory TYPE and FORM FACTOR, voltages, socket,
                   disk serial prefix, battery/PSU). Apply by rebuilding with it merged into
                   config.env. Only needed when the profile's memory type/form factor differ
                   from the build you already have.
  * profile.args — the per-VM `args:` line (-smbios type 0/1/2/3/4/11/17, -cpu ...). Works
                   with any build, no rebuild. Sets board/BIOS/CPU strings and the type-17
                   manufacturer/part/speed/serial (memory TYPE byte and FORM FACTOR are not
                   settable via -smbios, hence profile.env).

usage: gen-profile.py [--platform P] [--kind gaming|neutral] [--seed N] [--out DIR] [--host-sensors 0|1]
       gen-profile.py --list
Platforms: intel_desktop_lga1700, intel_desktop_lga1200, amd_desktop_am5, amd_desktop_am4,
           intel_laptop, server  (omit --platform to pick at random)
"""
import argparse
import json
import random
import re
import os
import shlex
import subprocess
import sys
import uuid
import importlib.util
from pathlib import Path

__version__ = "1.6.1"  # bump on every change to this script

CHIPSET_SPEC = importlib.util.spec_from_file_location(
    "chipset_map", str(Path(__file__).with_name("chipset_map.py")))
CHIPSET = importlib.util.module_from_spec(CHIPSET_SPEC)
CHIPSET_SPEC.loader.exec_module(CHIPSET)

# memory_type byte (SMBIOS 7.18.2): DDR3=0x18 DDR4=0x1a DDR5=0x22
# form_factor (7.18.1): DIMM=0x09 SODIMM=0x0d
DIMM, SODIMM = 0x09, 0x0D

# Memory classes tie the type byte, form factor, voltage and kits together, and each kit is
# (vendor, part, speed) so vendor/part/speed/form all agree (no Kingston part under a Corsair
# label, no DIMM part on a SODIMM board, no 3200 part clocked at 3600).
MEM_CLASS = {
    "ddr4_dimm": (0x1A, DIMM, 1200, [
        ("Kingston", "KF432C16BB/16", 3200), ("Corsair", "CMK16GX4M2B3200C16", 3200),
        ("G.Skill", "F4-3600C16-16GVKC", 3600), ("Crucial", "BL16G32C16U4B", 3200)]),
    "ddr5_dimm": (0x22, DIMM, 1100, [
        ("Kingston", "KF556C40BB-16", 5600), ("Corsair", "CMK32GX5M2B5600C36", 5600),
        ("G.Skill", "F5-6000J3038F16G", 6000), ("Crucial", "CT16G52C42U5", 5200)]),
    "ddr5_sodimm": (0x22, SODIMM, 1100, [
        ("Crucial", "CT16G56C46S5", 5600), ("Kingston", "KF556S40-16", 5600),
        ("Samsung", "M425R2GA3BB0-CQK", 4800), ("SK Hynix", "HMCG78AGBSA095N", 5600)]),
    "ddr4_rdimm": (0x1A, DIMM, 1200, [
        ("Samsung", "M393A2K40DB3-CWE", 3200), ("Micron", "MTA18ASF2G72PDZ-3G2", 3200),
        ("SK Hynix", "HMA82GR7DJR8N-XN", 3200)]),
}
FF_NAME = {DIMM: "DIMM", SODIMM: "SODIMM"}

AMI = "American Megatrends International, LLC."


def load_skin(path):
    """Load and validate a hardware-skin JSON produced by realpc-skin-collect.py.

    A skin carries one real donor machine's identity: SMBIOS bios/system/baseboard/chassis
    strings, ACPI OEM id/table-id, and the PCI subsystem id. It drives the per-VM -smbios
    type 0/1/2/3/11 overrides and a per-VM -machine x-oem-id/x-oem-table-id. The guest CPU
    (SMBIOS type 4) is NOT taken from the skin: Strong-real pins type 4 to the real host CPU,
    so a skin is only coherent on a host whose CPU matches the donor's (checked in main()).
    """
    data = json.loads(Path(path).read_text(encoding="utf-8"))
    sm = data.get("smbios") or {}
    for section in ("bios", "system", "baseboard", "chassis"):
        if not isinstance(sm.get(section), dict):
            raise ValueError(f"skin {path}: missing smbios.{section}")
    oem = data.get("acpi_oem") or {}
    oem_id = oem.get("id", "")
    oem_table_id = oem.get("table_id", "")
    # ACPI header fields are fixed-width: OEM ID 6 bytes, OEM Table ID 8 bytes. QEMU's
    # x-oem-id setter strncpy()s the value as-is, so the skin must hold the exact bytes
    # (space-padded, e.g. "DELL  " / "CBX3    ") or the per-VM OEM would differ from a real one.
    if len(oem_id) > 6 or len(oem_table_id) > 8:
        raise ValueError(f"skin {path}: acpi_oem id must be <=6 and table_id <=8 bytes")
    return data

# Nominal base frequency (Hz) per CPU model, matched by substring of the model string.
# This is the frequency a detector expects from CPUID.16H / the model's spec sheet, and the
# rate the invariant TSC ticks at on that part. Used only when --tsc-pin is set, to make the
# reported/measured TSC frequency agree with the CPU we claim in SMBIOS. Values are the
# advertised base clocks (Intel ARK / AMD spec).
CPU_BASE_HZ = {
    "i5-12400": 2_500_000_000, "i5-13400": 2_500_000_000,
    "i7-12700K": 3_600_000_000, "i7-13700K": 3_400_000_000,
    "i5-10400": 2_900_000_000, "i5-11400": 2_600_000_000,
    "i7-10700K": 3_800_000_000, "i7-11700K": 3_600_000_000,
    "i5-1240P": 1_700_000_000, "i7-1355U": 1_700_000_000,
    "i7-12700H": 2_300_000_000, "i7-13700H": 2_400_000_000,
    "Ryzen 5 7600": 3_800_000_000, "Ryzen 7 7700": 3_800_000_000,
    "Ryzen 7 7800X3D": 4_200_000_000, "Ryzen 9 7900X": 4_700_000_000,
    "Ryzen 5 5600G": 3_900_000_000, "Ryzen 5 5600": 3_500_000_000,
    "Ryzen 7 5800X": 3_800_000_000, "Ryzen 7 5700X": 3_400_000_000,
    "Silver 4314": 2_400_000_000, "Gold 5318Y": 2_100_000_000, "Gold 6338": 2_000_000_000,
}


def cpu_base_hz(cpu_name):
    # longest key first so "Ryzen 5 5600G" wins over "Ryzen 5 5600"
    for key in sorted(CPU_BASE_HZ, key=len, reverse=True):
        if key in cpu_name:
            return CPU_BASE_HZ[key]
    return None

PLATFORMS = {
    "intel_desktop_lga1700": {
        "socket": "LGA1700", "mem_class": "ddr4_dimm", "cpu_vendor": "Intel(R) Corporation",
        "cpus_neutral": ["12th Gen Intel(R) Core(TM) i5-12400",
                         "13th Gen Intel(R) Core(TM) i5-13400"],
        "cpus_gaming": ["12th Gen Intel(R) Core(TM) i7-12700K",
                        "13th Gen Intel(R) Core(TM) i7-13700K"],
        "boards": [("Micro-Star International Co., Ltd.", "PRO B760M-P"),
                   ("ASUSTeK COMPUTER INC.", "PRIME B760M-A"),
                   ("Gigabyte Technology Co., Ltd.", "B760M DS3H"),
                   ("Maxsun", "MS-Terminator B760M")],
        "chassis": 3, "bios_vendor": AMI, "oui": ["2C:F0:5D", "04:D4:C4", "00:D8:61"],
    },
    "intel_desktop_lga1200": {
        "socket": "LGA1200", "mem_class": "ddr4_dimm", "cpu_vendor": "Intel(R) Corporation",
        "cpus_neutral": ["Intel(R) Core(TM) i5-10400", "Intel(R) Core(TM) i5-11400"],
        "cpus_gaming": ["Intel(R) Core(TM) i7-10700K", "Intel(R) Core(TM) i7-11700K"],
        "boards": [("ASUSTeK COMPUTER INC.", "PRIME B560M-A"),
                   ("Micro-Star International Co., Ltd.", "B560M PRO-VDH"),
                   ("Gigabyte Technology Co., Ltd.", "B560M DS3H")],
        "chassis": 3, "bios_vendor": AMI, "oui": ["2C:F0:5D", "04:D4:C4"],
    },
    "amd_desktop_am5": {
        "socket": "AM5", "mem_class": "ddr5_dimm", "cpu_vendor": "Advanced Micro Devices, Inc.",
        "cpus_neutral": ["AMD Ryzen 5 7600 6-Core Processor",
                         "AMD Ryzen 7 7700 8-Core Processor"],
        "cpus_gaming": ["AMD Ryzen 7 7800X3D 8-Core Processor",
                        "AMD Ryzen 9 7900X 12-Core Processor"],
        "boards": [("ASUSTeK COMPUTER INC.", "TUF GAMING B650-PLUS"),
                   ("Micro-Star International Co., Ltd.", "MAG B650 TOMAHAWK WIFI"),
                   ("Gigabyte Technology Co., Ltd.", "B650 AORUS ELITE AX")],
        "chassis": 3, "bios_vendor": AMI, "oui": ["04:D4:C4", "2C:F0:5D", "A8:5E:45"],
    },
    "amd_desktop_am4": {
        "socket": "AM4", "mem_class": "ddr4_dimm", "cpu_vendor": "Advanced Micro Devices, Inc.",
        "cpus_neutral": ["AMD Ryzen 5 5600 6-Core Processor",
                         "AMD Ryzen 5 5600G with Radeon Graphics"],
        "cpus_gaming": ["AMD Ryzen 7 5800X 8-Core Processor",
                        "AMD Ryzen 7 5700X 8-Core Processor"],
        "boards": [("ASUSTeK COMPUTER INC.", "TUF GAMING B550-PLUS"),
                   ("Micro-Star International Co., Ltd.", "B550-A PRO"),
                   ("Gigabyte Technology Co., Ltd.", "B550 AORUS ELITE V2")],
        "chassis": 3, "bios_vendor": AMI, "oui": ["04:D4:C4", "2C:F0:5D"],
    },
    "intel_laptop": {
        "socket": "BGA1744", "mem_class": "ddr5_sodimm", "cpu_vendor": "Intel(R) Corporation",
        "cpus_neutral": ["12th Gen Intel(R) Core(TM) i5-1240P",
                         "13th Gen Intel(R) Core(TM) i7-1355U"],
        "cpus_gaming": ["12th Gen Intel(R) Core(TM) i7-12700H",
                        "13th Gen Intel(R) Core(TM) i7-13700H"],
        "boards": [("LENOVO", "20U9"), ("Dell Inc.", "0K3WPT"), ("HP", "8A78")],
        "chassis": 10, "bios_vendor_oem": True,
        "bios_vendors": ["LENOVO", "Dell Inc.", "Insyde Corp."],
        "oui": ["8C:16:45", "E8:6F:38", "B0:22:7A"],
    },
    "server": {
        "socket": "LGA4189", "mem_class": "ddr4_rdimm", "cpu_vendor": "Intel(R) Corporation",
        "cpus_neutral": ["Intel(R) Xeon(R) Silver 4314 CPU @ 2.40GHz",
                         "Intel(R) Xeon(R) Gold 5318Y CPU @ 2.10GHz"],
        "cpus_gaming": ["Intel(R) Xeon(R) Gold 6338 CPU @ 2.00GHz"],
        "boards": [("Supermicro", "X12DPi-N6"), ("Dell Inc.", "0H5J3T")],
        "chassis": 23, "bios_vendor": AMI, "oui": ["3C:EC:EF", "B4:96:91"],
    },
}

# Version, release date and numeric system-BIOS release are one board record, not independent
# random strings. These are identity metadata only; firmware behavior is still OVMF/SeaBIOS.
BOARD_BIOS = {
    "PRO B760M-P": ("1.10", "01/18/2023", "1.10"),
    "PRIME B760M-A": ("0402", "01/13/2023", "1.0"),
    "B760M DS3H": ("F1", "01/06/2023", "1.0"),
    "MS-Terminator B760M": ("1.0", "02/10/2023", "1.0"),
    "PRIME B560M-A": ("0402", "03/19/2021", "1.0"),
    "B560M PRO-VDH": ("1.00", "03/16/2021", "1.0"),
    "B560M DS3H": ("F1", "03/15/2021", "1.0"),
    "TUF GAMING B650-PLUS": ("0607", "01/20/2023", "1.0"),
    "MAG B650 TOMAHAWK WIFI": ("1.10", "01/31/2023", "1.10"),
    "B650 AORUS ELITE AX": ("F3", "01/12/2023", "1.0"),
    "TUF GAMING B550-PLUS": ("2403", "03/17/2022", "1.0"),
    "B550-A PRO": ("1.70", "03/11/2022", "1.70"),
    "B550 AORUS ELITE V2": ("F14", "03/25/2022", "1.0"),
    "20U9": ("N27ET38W (1.24)", "06/15/2022", "1.24"),
    "0K3WPT": ("1.12.0", "05/20/2022", "1.12"),
    "8A78": ("F.15", "04/22/2022", "1.15"),
    "X12DPi-N6": ("1.2", "02/18/2022", "1.2"),
    "0H5J3T": ("1.6.0", "03/04/2022", "1.6"),
}


def qemu_opt(value):
    """Escape a value for QEMU's comma-separated option parser."""
    return str(value).replace(",", ",,")


def rnd_hex(n):
    return "".join(random.choice("0123456789ABCDEF") for _ in range(n))


def rnd_digits(n):
    return "".join(random.choice("0123456789") for _ in range(n))


def rnd_alnum(n):
    return "".join(random.choice("ABCDEFGHJKLMNPQRSTUVWXYZ0123456789") for _ in range(n))


def detect_host_vendor(path="/proc/cpuinfo"):
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                if line.startswith("vendor_id") and ":" in line:
                    return {"GenuineIntel": "intel", "AuthenticAMD": "amd"}.get(
                        line.split(":", 1)[1].strip(), "unknown")
    except OSError:
        pass
    return "unknown"


def platform_vendor(platform):
    return "intel" if PLATFORMS[platform]["cpu_vendor"].startswith("Intel") else "amd"


def detect_host_cpu_model(path="/proc/cpuinfo"):
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                if line.startswith("model name") and ":" in line:
                    return line.split(":", 1)[1].strip()
    except OSError:
        pass
    return None


def detect_host_processor_id(path="/proc/cpuinfo"):
    fields = {}
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                if ":" in line:
                    key, value = line.split(":", 1)
                    if key.strip() in ("cpu family", "model", "stepping") and key.strip() not in fields:
                        fields[key.strip()] = int(value.strip())
    except (OSError, ValueError):
        pass
    if not all(key in fields for key in ("cpu family", "model", "stepping")):
        raise ValueError("cannot derive host processor ID from /proc/cpuinfo")
    family, model, stepping = fields["cpu family"], fields["model"], fields["stepping"]
    extended_family = family - 15 if family == 15 else 0
    return ((extended_family & 0xff) << 20) | ((model >> 4) << 16) | \
           ((family & 0x0f) << 8) | ((model & 0x0f) << 4) | (stepping & 0x0f)


def detect_host_family_model(path="/proc/cpuinfo"):
    """Return (display_family, display_model) ints from /proc/cpuinfo, or None.

    Linux already folds the CPUID extended family/model bits into these two fields, so they
    are the effective family and model that identify a microarchitecture.
    """
    fields = {}
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                if ":" not in line:
                    continue
                key, value = line.split(":", 1)
                key = key.strip()
                if key in ("cpu family", "model") and key not in fields:
                    fields[key] = int(value.strip())
                if len(fields) == 2:
                    break
    except (OSError, ValueError):
        return None
    if "cpu family" not in fields or "model" not in fields:
        return None
    return fields["cpu family"], fields["model"]


SOCKET_ALIASES = {
    "LGA1151": "LGA1151", "SOCKETLGA1151": "LGA1151",
    "LGA1200": "LGA1200", "SOCKETLGA1200": "LGA1200",
    "LGA1700": "LGA1700", "SOCKETLGA1700": "LGA1700",
    "LGA4189": "LGA4189", "SOCKETLGA4189": "LGA4189",
    "BGA1744": "BGA1744", "SOCKETBGA1744": "BGA1744",
    "AM4": "AM4", "SOCKETAM4": "AM4",
    "AM5": "AM5", "SOCKETAM5": "AM5",
}

KNOWN_SOCKETS = frozenset(SOCKET_ALIASES.values())


def socket_alias(value):
    normalized = value.strip().upper().replace(" ", "")
    return SOCKET_ALIASES.get(normalized)


def detect_host_socket():
    """Read the physical socket from SMBIOS; never infer it from a CPU SKU.

    Board vendors often put an internal designator such as U3E1 in Socket
    Designation. That string is not a socket type and is reused across LGA
    generations. SMBIOS Type 4 Upgrade carries values such as Socket LGA1200,
    so use it only when the designation itself is not a known socket.
    """
    try:
        result = subprocess.run(["dmidecode", "-t", "processor"], check=True,
                                capture_output=True, text=True)
    except (OSError, subprocess.CalledProcessError):
        return None
    designation = None
    upgrade = None
    for line in result.stdout.splitlines():
        stripped = line.strip()
        if designation is None and stripped.startswith("Socket Designation:"):
            raw = stripped.split(":", 1)[1]
            designation = socket_alias(raw) or raw.strip().upper().replace(" ", "")
        elif upgrade is None and stripped.startswith("Upgrade:"):
            upgrade = socket_alias(stripped.split(":", 1)[1])
    if designation in set(SOCKET_ALIASES.values()):
        return designation
    return upgrade or designation


# Physical socket by CPU microarchitecture (CPUID display family, model). Used ONLY as a
# fallback when SMBIOS carries no real socket type: many OEM/consumer boards report an
# internal reference designator such as U3E1 in Socket Designation and "Other" in Upgrade.
# Each microarchitecture here ships in exactly one socket, so this is a fact, not a guess. A
# CPU that is not listed returns None and the caller asks for an explicit --socket instead.
CPU_SOCKET_MAP = {
    # Intel, family 6 — desktop
    ("intel", 6, 165): "LGA1200",   # Comet Lake-S  (10th gen Core desktop)
    ("intel", 6, 167): "LGA1200",   # Rocket Lake-S (11th gen Core desktop)
    ("intel", 6, 151): "LGA1700",   # Alder Lake-S  (12th gen Core desktop)
    ("intel", 6, 183): "LGA1700",   # Raptor Lake-S (13th gen Core desktop)
    ("intel", 6, 191): "LGA1700",   # Raptor Lake-S refresh (14th gen Core desktop)
    # Intel, family 6 — mobile / server
    ("intel", 6, 154): "BGA1744",   # Alder Lake-P  (12th gen Core mobile)
    ("intel", 6, 186): "BGA1744",   # Raptor Lake-P (13th gen Core mobile)
    ("intel", 6, 106): "LGA4189",   # Ice Lake-SP   (3rd gen Xeon Scalable)
    # AMD, family 23 (Zen / Zen+ / Zen2) — AM4
    ("amd", 23, 1):   "AM4",        # Summit Ridge  (Zen,  Ryzen 1000)
    ("amd", 23, 8):   "AM4",        # Pinnacle Ridge (Zen+, Ryzen 2000)
    ("amd", 23, 24):  "AM4",        # Picasso       (Zen+ APU, Ryzen 3000G)
    ("amd", 23, 96):  "AM4",        # Renoir        (Zen2 APU, Ryzen 4000G)
    ("amd", 23, 113): "AM4",        # Matisse       (Zen2, Ryzen 3000)
    # AMD, family 25 (Zen3 / Zen4) — socket depends on the model
    ("amd", 25, 33):  "AM4",        # Vermeer       (Zen3, Ryzen 5000)
    ("amd", 25, 80):  "AM4",        # Cezanne       (Zen3 APU, Ryzen 5000G)
    ("amd", 25, 97):  "AM5",        # Raphael       (Zen4, Ryzen 7000)
    # AMD, family 26 (Zen5) — AM5
    ("amd", 26, 68):  "AM5",        # Granite Ridge (Zen5, Ryzen 9000)
}


def socket_from_cpu(vendor, family_model):
    """Infer the physical socket from the host CPU microarchitecture.

    family_model is the (display_family, display_model) tuple from detect_host_family_model.
    Returns a socket only for a CPU identified unambiguously, otherwise None so the caller
    does not guess.
    """
    if not family_model:
        return None
    family, model = family_model
    return CPU_SOCKET_MAP.get((vendor, family, model))


def detect_host_topology():
    result = subprocess.run(["lscpu", "-J"], check=True, capture_output=True, text=True,
                            env={**os.environ, "LC_ALL": "C"})
    fields = {item["field"]: item["data"] for item in json.loads(result.stdout)["lscpu"]}
    names = {"sockets": "Socket(s):", "cores": "Core(s) per socket:",
             "threads": "Thread(s) per core:"}
    topology = {}
    for key, name in names.items():
        try:
            topology[key] = int(fields[name])
        except (KeyError, ValueError) as exc:
            raise ValueError(f"cannot read host topology field {name}") from exc
        if topology[key] < 1:
            raise ValueError(f"invalid host topology field {name}")
    return topology


def cache_size_kb(value):
    match = re.fullmatch(r"(\d+(?:\.\d+)?)([KMG]?)", value)
    if not match:
        raise ValueError(f"unsupported cache size {value!r}")
    scale = {"": 1 / 1024, "K": 1, "M": 1024, "G": 1024 * 1024}[match.group(2)]
    size = float(match.group(1)) * scale
    if size != int(size) or size < 1:
        raise ValueError(f"cache size is not an integer KiB value: {value!r}")
    return int(size)


def detect_host_caches():
    result = subprocess.run(
        ["lscpu", "-C=NAME,ONE-SIZE,WAYS,TYPE,LEVEL"], check=True,
        capture_output=True, text=True, env={**os.environ, "LC_ALL": "C"})
    caches = []
    for line in result.stdout.splitlines()[1:]:
        fields = line.split()
        if len(fields) != 5:
            continue
        name, size, ways, kind, level = fields
        caches.append({"name": name, "size_kb": cache_size_kb(size), "ways": int(ways),
                       "type": kind, "level": int(level)})
    for level in (1, 2, 3):
        if not any(cache["level"] == level for cache in caches):
            raise ValueError(f"host cache level {level} is missing from lscpu")
    return caches


def gen(platform, kind, host_sensors, pmu=True, tsc_pin=False, host_vendor="unknown",
        cpu_source="host", host_cpu_model=None, cpu_model=None, chipset_map=None, cloak=False,
        dse=False, cpu_pm=False, skin=None):
    p = PLATFORMS[platform]
    if host_vendor != "unknown" and host_vendor != platform_vendor(platform):
        raise ValueError(f"platform {platform} does not match {host_vendor} host CPU")
    if cpu_source not in ("host", "model"):
        raise ValueError("cpu_source must be 'host' or 'model'")
    mem_type, mem_form, mem_volt, kits = MEM_CLASS[p["mem_class"]]
    cpus = p["cpus_gaming"] if kind == "gaming" else p["cpus_neutral"]
    if cpu_source == "host":
        if not host_cpu_model or not host_cpu_model.strip():
            raise ValueError("Strong-real requires the exact host CPU model")
        cpu = host_cpu_model.strip()
        if cpu_model is not None:
            raise ValueError("an arbitrary CPU model is forbidden when cpu_source=host")
    else:
        cpu = cpu_model.strip() if cpu_model else random.choice(cpus)
        if not cpu or any(ord(c) < 32 for c in cpu):
            raise ValueError("model mode requires a printable, non-empty CPU SKU")
    topology = detect_host_topology() if cpu_source == "host" else None
    caches = detect_host_caches() if cpu_source == "host" else []
    records = (chipset_map or {}).get("records", [])
    mapped_boards = [(record, (record["board"]["manufacturer"], record["board"]["product"]))
                     for record in records
                     if record["board"]["socket"].upper() == p["socket"].upper()
                     and (record["board"]["manufacturer"], record["board"]["product"]) in p["boards"]]
    chipset_record, (board_vendor, board_model) = (random.choice(mapped_boards)
        if mapped_boards else (None, random.choice(p["boards"])))
    mem_vendor, mem_part, speed = random.choice(kits)
    serial17 = rnd_hex(8)
    asset17 = rnd_digits(10)
    board_serial = rnd_alnum(10)
    system_serial = rnd_alnum(12)
    chassis_serial = rnd_alnum(12)
    board_asset = rnd_alnum(8)
    chassis_asset = rnd_alnum(8)
    sys_uuid = str(uuid.UUID(int=random.getrandbits(128), version=4))
    oui = random.choice(p["oui"])
    mac = oui + ":" + ":".join(rnd_hex(2) for _ in range(3))
    family = "Notebook" if p["chassis"] == 10 else ("Server" if p["chassis"] == 23 else "Desktop")

    # Identity strings. Default (no skin): system, baseboard and chassis all read as one board,
    # which is how the random/platform profiles have always rendered. A skin separates them,
    # because a real OEM machine has distinct system product ("OptiPlex 5080"), baseboard part
    # ("0D9JG3") and chassis maker.
    system_manufacturer = board_vendor
    system_product = board_model
    system_family = family
    system_sku = board_model
    baseboard_manufacturer = board_vendor
    baseboard_product = board_model
    chassis_manufacturer = board_vendor
    chassis_type = p["chassis"]
    oem_id = oem_table_id = None
    skin_subsys = None

    if skin:
        sm = skin["smbios"]
        bios_vendor = sm["bios"].get("vendor") or AMI
        bios_ver = sm["bios"].get("version", "")
        bios_date = sm["bios"].get("date", "")
        bios_release = sm["bios"].get("release", bios_ver)
        system_manufacturer = sm["system"].get("manufacturer", board_vendor)
        system_product = sm["system"].get("product", board_model)
        system_family = sm["system"].get("family") or family
        system_sku = sm["system"].get("sku") or system_product
        baseboard_manufacturer = sm["baseboard"].get("manufacturer", system_manufacturer)
        baseboard_product = sm["baseboard"].get("product", board_model)
        chassis_manufacturer = sm["chassis"].get("manufacturer", system_manufacturer)
        try:
            chassis_type = int(sm["chassis"].get("type", p["chassis"]))
        except (TypeError, ValueError):
            chassis_type = p["chassis"]
        board_vendor, board_model = baseboard_manufacturer, baseboard_product
        mem = sm.get("memory")
        if isinstance(mem, dict) and mem.get("part"):
            mem_vendor = mem.get("manufacturer", mem_vendor)
            mem_part = mem["part"]
            speed = int(mem.get("speed", speed))
        oem = skin.get("acpi_oem") or {}
        oem_id = oem.get("id") or None
        oem_table_id = oem.get("table_id") or None
        sub = skin.get("pci_subsystem") or {}
        if sub.get("vendor") and sub.get("device"):
            sv = int(str(sub["vendor"]), 16) if isinstance(sub["vendor"], str) else int(sub["vendor"])
            sd = int(str(sub["device"]), 16) if isinstance(sub["device"], str) else int(sub["device"])
            skin_subsys = (f"0x{sv:04x}", f"0x{sd:04x}")
    else:
        bios_ver, bios_date, bios_release = BOARD_BIOS[board_model]
        if p.get("bios_vendor_oem"):
            bios_vendor = {"LENOVO": "LENOVO", "Dell Inc.": "Dell Inc.", "HP": "HP"}[board_vendor]
        else:
            bios_vendor = p["bios_vendor"]
    processor_id = detect_host_processor_id()

    env = {
        "MEM_TYPE_HEX": f"0x{mem_type:02x}",
        "MEM_FORM_FACTOR_HEX": f"0x{mem_form:02x}",
        "MEM_SPEED": str(speed),
        "MEM_VENDOR": mem_vendor,
        "MEM_PART": mem_part,
        "MEM_VMIN": str(mem_volt),
        "MEM_VMAX": str(mem_volt),
        "MEM_VCFG": str(mem_volt),
        "MEM_ERROR_CORRECTION_HEX": "0x06" if p["mem_class"] == "ddr4_rdimm" else "0x03",
        "MEM_TYPE_DETAIL_HEX": "0x0080" if p["mem_class"] == "ddr4_rdimm" else "0x0002",
        "CPU_SOCKET": p["socket"],
    }
    if chipset_record:
        subvendor, subdevice = CHIPSET.subsystem_identity(chipset_record)
        env["SUBSYS_VENDOR_HEX"] = f"0x{subvendor:04x}"
        env["SUBSYS_DEVICE_HEX"] = f"0x{subdevice:04x}"
    # A skin's subsystem id wins: record it so a rebuild with STRONG_SUBSYS_IDS=1 reproduces the
    # donor board's onboard-device subsystem. Per-VM subsystem (a machine property) is a later
    # build; until then this is the build-time fallback and matches the active skin's board.
    if skin_subsys:
        env["SUBSYS_VENDOR_HEX"], env["SUBSYS_DEVICE_HEX"] = skin_subsys

    # -cpu options: a real CPU exposes an architectural PMU (CPUID.0AH) and a fixed TSC
    # frequency. pmu=on turns on KVM's in-guest PMU so CPUID.0AH is non-zero (its absence is
    # a VM tell). tsc-frequency pins the reported/measured TSC rate to the claimed model's
    # base clock (opt-in; see the warning in main()).
    # invtsc exposes CPUID.80000007H:EDX.invtsc (invariant TSC), which every modern physical
    # CPU reports; it also keeps the guest TSC stable, reducing the jitter that timing-based
    # hypervisor checks look for. Real hardware has it, so expose it unconditionally.
    cpu_opts = ["host", "host-cache-info=on", "hypervisor=off",
                # kvm=off hides the KVM paravirt CPUID leaf (0x40000000) for THIS VM only,
                # replacing the old host-wide source edit. kvm-pv-enforce-cpuid=on makes the
                # guest fault (#GP) on any KVM PV MSR/hypercall not advertised in CPUID, so
                # stock KVM enforces it without a custom kernel module.
                "kvm=off", "kvm-pv-enforce-cpuid=on",
                "vmware-cpuid-freq=false", "enforce=false", "host-phys-bits=true",
                "invtsc"]
    if pmu:
        cpu_opts.append("pmu=on")
    tsc_hz = cpu_base_hz(cpu) if tsc_pin else None
    if tsc_pin and tsc_hz:
        cpu_opts.append(f"tsc-frequency={tsc_hz}")
    if host_sensors and host_vendor == "intel":
        cpu_opts.append("host-sensors=on")
    # realpc-cloak: the dedicated per-VM opt-in. The patched kvm.ko applies anti-detection only
    # to VMs carrying this marker, so a host with the module loaded leaves normal VMs untouched.
    if cloak:
        cpu_opts.append("realpc-cloak=on")
    # realpc-dse: the per-VM DSE write-zero opt-in. The patched kvm.ko locates and zeroes
    # CI!g_CiOptions for VMs carrying this marker only. Requires HVCI OFF in the guest.
    if dse:
        cpu_opts.append("realpc-dse=on")
    # Per-VM ACPI OEM: a skin sets x-oem-id / x-oem-table-id on this VM's -machine only, so each
    # skinned VM carries its donor's OEM without a rebuild and other VMs keep the house default.
    # The value must be the exact ACPI bytes (space-padded): QEMU strncpy()s it as given. Single-
    # quote the whole -machine token so embedded spaces survive Proxmox/shell word-splitting.
    machine_opts = ["vmport=off"]
    if oem_id:
        machine_opts.append(f"x-oem-id={oem_id}")
    if oem_table_id:
        machine_opts.append(f"x-oem-table-id={oem_table_id}")
    machine_arg = ",".join(machine_opts)
    machine_token = f"'{machine_arg}'" if (oem_id or oem_table_id) else machine_arg
    args = (
        "-cpu " + ",".join(cpu_opts) + " "
        f'-smbios type=0,vendor="{qemu_opt(bios_vendor)}",version="{qemu_opt(bios_ver)}",date={qemu_opt(bios_date)},release={qemu_opt(bios_release)},uefi=on '
        f'-smbios type=1,manufacturer="{qemu_opt(system_manufacturer)}",product="{qemu_opt(system_product)}",version="1.0",serial={qemu_opt(system_serial)},uuid={sys_uuid},sku="{qemu_opt(system_sku)}",family="{qemu_opt(system_family)}" '
        f'-smbios type=2,manufacturer="{qemu_opt(baseboard_manufacturer)}",product="{qemu_opt(baseboard_product)}",version="1.0",serial={qemu_opt(board_serial)},asset={qemu_opt(board_asset)},location="System Board" '
        f'-smbios type=3,manufacturer="{qemu_opt(chassis_manufacturer)}",type={chassis_type},version="1.0",serial={qemu_opt(chassis_serial)},asset={qemu_opt(chassis_asset)},sku="{qemu_opt(system_sku)}" '
        f'-smbios type=4,sock_pfx="{qemu_opt(p["socket"])}",manufacturer="{qemu_opt(p["cpu_vendor"])}",version="{qemu_opt(cpu)}",processor-id=0x{processor_id:08x} '
        f'-smbios type=11,value="{qemu_opt(system_manufacturer)}",value="Board: {qemu_opt(baseboard_product)}" '
        f'-smbios type=17,loc_pfx="DIMM",bank="BANK",manufacturer="{qemu_opt(mem_vendor)}",part="{qemu_opt(mem_part)}",speed={speed},serial={qemu_opt(serial17)},asset={qemu_opt(asset17)} '
        '-smbios type=41,designation="Onboard LAN",kind=ethernet,instance=1,pcidev=net0 '
        # Advertise S3/S4 sleep states. q35 disables them by default, so GetPwrCapabilities()
        # reports no S1-S4 support (a VM tell vmaware flags). A real desktop advertises S3/S4.
        '-global ICH9-LPC.disable_s3=0 -global ICH9-LPC.disable_s4=0 '
        # Fixed-topology desktop: disable CPU-hotplug SMI (a fully populated VM has no hotplug)
        # and the VMware backdoor I/O port 0x5658 that detectors probe. NOTE: ACPI PCI hotplug
        # is deliberately LEFT ON. Proxmox q35 attaches the NIC to a hotplug-capable
        # pcie-root-port, so acpi-pci-hotplug-with-bridge-support=off makes the guest lose the
        # NIC entirely -- do not re-add it here.
        '-global ICH9-LPC.x-smi-cpu-hotplug=off '
        '-global ICH9-LPC.x-smi-cpu-hotunplug=off '
        '-machine ' + machine_token
    )
    # cpu-pm=on passes native MWAIT/HLT/PAUSE and per-core APERF/MPERF to the guest, but it is
    # only correct when every vCPU is pinned 1:1 to a physical core. It stays inert (cpu_pm
    # defaults off) until the operator pins the vCPUs; enabling it unpinned can idle host
    # cores other VMs are using.
    if cpu_pm:
        args += " -overcommit cpu-pm=on"
    summary = {
        "platform": platform, "kind": kind, "cpu_source": cpu_source,
        "cpu": cpu, "host_vendor": host_vendor,
        "topology": topology, "caches": caches,
        "skin": (skin.get("host") or "unnamed") if skin else "none",
        "acpi_oem": f"{oem_id} / {oem_table_id}" if oem_id else "house default",
        "system": f"{system_manufacturer} {system_product}",
        "board": f"{baseboard_manufacturer} {baseboard_product}", "socket": p["socket"],
        "memory": f"{mem_vendor} {mem_part} @ {speed} MT/s (type 0x{mem_type:02x}, {FF_NAME[mem_form]})",
        "bios": f"{bios_vendor} {bios_ver} ({bios_date})", "mac": mac, "uuid": sys_uuid,
        "bios_record": {"vendor": bios_vendor, "version": bios_ver,
                        "date": bios_date, "release": bios_release},
        "chassis_type": p["chassis"], "memory_module_mb": 16384,
        "processor_id": f"0x{processor_id:08x}",
        "psu": {"location": "Chassis rear", "name": "PSU 1", "manufacturer": "FSP Group",
                "serial": "PSU" + rnd_alnum(9), "asset": "PSU-01",
                "model": "FSP1000-50AGT" if p["chassis"] == 23 else "FSP650-50EGN",
                "revision": "1.0", "capacity_w": 1000 if p["chassis"] == 23 else 650},
        "battery": {"location": "System battery", "manufacturer": "SMP",
                    "date": "03/15/2023", "serial": "BAT" + rnd_alnum(9),
                    "name": board_model + " Battery", "capacity_mwh": 60000,
                    "voltage_mv": 15400},
        "chipset": ("real-dump " + CHIPSET.board_key(chipset_record["board"])
                    if chipset_record else "unmapped; identity-only QEMU defaults"),
        "pmu": "on" if pmu else "off",
        "tsc": (f"pinned {tsc_hz/1e9:.2f} GHz" if (tsc_pin and tsc_hz)
                else ("host (not pinned)" if not tsc_pin
                      else "host (no base-freq known for this model)")),
    }
    return env, args, summary, (mem_type, mem_form), (tsc_pin and tsc_hz is not None)


def main():
    print(f"gen-profile.py version {__version__}", flush=True)
    ap = argparse.ArgumentParser()
    ap.add_argument("--platform", choices=list(PLATFORMS))
    ap.add_argument("--kind", choices=["gaming", "neutral"], default="neutral")
    ap.add_argument("--cpu-source", choices=["host", "model"], default="host",
                    help="host: exact host CPU identity; model: Strong-skin skeleton")
    ap.add_argument("--cpu-model", help="SKU for --cpu-source model; forbidden in host mode")
    ap.add_argument("--host-cpu-model", help=argparse.SUPPRESS)
    ap.add_argument("--chipset-map", default=str(Path(__file__).resolve().parents[1] /
                                                   "profiles" / "chipset-map.json"))
    ap.add_argument("--socket", help="physical host socket; default: dmidecode")
    ap.add_argument("--seed", type=int)
    ap.add_argument("--vmid", help="stable VM identifier recorded in profile.conf")
    ap.add_argument("--out", default=".")
    ap.add_argument("--host-sensors", type=int, choices=[0, 1], default=1)
    ap.add_argument("--cpu-pm", type=int, choices=[0, 1], default=0,
                    help="add -overcommit cpu-pm=on (native MWAIT/HLT + per-core APERF/MPERF); "
                         "default 0 - only enable after pinning the VM's vCPUs 1:1")
    ap.add_argument("--cloak", type=int, choices=[0, 1], default=0,
                    help="emit the realpc-cloak marker so the patched kvm.ko cloaks only this VM "
                         "(default 0: cloak=on currently bootloops Windows, so it is opt-in)")
    ap.add_argument("--realpc-dse", type=int, choices=[0, 1], default=0,
                    help="emit the realpc-dse marker so the patched kvm.ko zeroes CI!g_CiOptions "
                         "(DSE off) for this VM only (default 0; requires HVCI OFF in the guest)")
    ap.add_argument("--skin", help="hardware-skin JSON (realpc-skin-collect.py output); applies a "
                                   "real donor machine's SMBIOS identity and ACPI OEM per VM. "
                                   "The guest CPU stays the real host CPU (Strong-real).")
    ap.add_argument("--host-vendor", choices=["auto", "intel", "amd", "unknown"], default="auto",
                    help="real host CPU vendor; auto reads /proc/cpuinfo and prevents a "
                         "profile for the other vendor")
    ap.add_argument("--pmu", type=int, choices=[0, 1], default=1,
                    help="expose an architectural PMU to the guest (default on; its absence "
                         "is a VM tell)")
    ap.add_argument("--tsc-pin", type=int, choices=[0, 1], default=0,
                    help="pin tsc-frequency to the claimed CPU's base clock (default off; "
                         "needs host hardware TSC scaling and breaks live migration)")
    ap.add_argument("--list", action="store_true")
    a = ap.parse_args()
    if a.list:
        for k, v in PLATFORMS.items():
            mt, mf, _, _ = MEM_CLASS[v["mem_class"]]
            print(f"{k:24s} socket={v['socket']:9s} mem=0x{mt:02x} {FF_NAME[mf]}")
        return
    if a.seed is not None:
        random.seed(a.seed)
    host_vendor = detect_host_vendor() if a.host_vendor == "auto" else a.host_vendor
    host_cpu_model = (a.host_cpu_model or detect_host_cpu_model()
                      if a.cpu_source == "host" else None)
    if host_vendor == "unknown" and not a.platform:
        ap.error("cannot detect the host CPU vendor; specify --platform and --host-vendor explicitly")
    if a.cpu_source == "host" and not host_cpu_model:
        ap.error("cannot read the host CPU model from /proc/cpuinfo")
    socket = a.socket or (detect_host_socket() if a.cpu_source == "host" else None)
    # Many OEM/consumer boards report an internal designator (e.g. U3E1) in SMBIOS instead of
    # a socket type. When the user did not pass --socket and the detected value is not a real
    # socket, fall back to the CPU microarchitecture, which maps to exactly one socket.
    if a.cpu_source == "host" and not a.socket and (not socket or socket.upper() not in KNOWN_SOCKETS):
        inferred = socket_from_cpu(host_vendor, detect_host_family_model())
        if inferred:
            if socket and socket.upper() not in KNOWN_SOCKETS:
                print(f"gen-profile: SMBIOS socket designation {socket!r} is not a socket type; "
                      f"using {inferred} inferred from the host CPU", file=sys.stderr)
            socket = inferred
    compatible = [name for name in PLATFORMS
                  if (host_vendor == "unknown" or platform_vendor(name) == host_vendor)
                  and (not socket or PLATFORMS[name]["socket"].upper() == socket.upper())]
    if not compatible:
        ap.error(f"no platform matches host vendor {host_vendor} and socket {socket or 'unknown'}")
    if not a.platform and a.cpu_source == "host" and not socket:
        ap.error("cannot detect the host socket; pass --socket explicitly (do not guess it)")
    platform = a.platform or random.choice(compatible)
    if platform not in compatible:
        ap.error(f"platform {platform} does not match host vendor {host_vendor} and socket {socket or 'unknown'}")
    chipset_path = Path(a.chipset_map)
    chipset_map = json.loads(chipset_path.read_text()) if chipset_path.exists() else None
    skin = load_skin(a.skin) if a.skin else None
    if skin and a.cpu_source == "host" and host_cpu_model:
        donor_cpu = ((skin.get("cpu") or {}).get("model_name")
                     or (skin.get("cpu") or {}).get("version") or "")
        if donor_cpu and donor_cpu.strip() and donor_cpu.strip() not in host_cpu_model \
                and host_cpu_model not in donor_cpu.strip():
            print(f"gen-profile: WARNING: skin donor CPU {donor_cpu!r} differs from the host CPU "
                  f"{host_cpu_model!r}. SMBIOS type 4 stays the host CPU (Strong-real); the board "
                  f"identity may claim a machine that does not ship this CPU.", file=sys.stderr)
    env, args, summary, (mem_type, mem_form), tsc_pinned = gen(
        platform, a.kind, a.host_sensors, pmu=bool(a.pmu), tsc_pin=bool(a.tsc_pin),
        host_vendor=host_vendor, cpu_source=a.cpu_source,
        host_cpu_model=host_cpu_model, cpu_model=a.cpu_model, chipset_map=chipset_map,
        cloak=bool(a.cloak), dse=bool(a.realpc_dse), cpu_pm=bool(a.cpu_pm), skin=skin)

    import os
    os.makedirs(a.out, exist_ok=True)
    envp = os.path.join(a.out, "profile.env")
    argp = os.path.join(a.out, "profile.args")
    confp = os.path.join(a.out, "profile.conf")
    jsonp = os.path.join(a.out, "profile.json")
    with open(envp, "w") as f:
        f.write("# Build-time profile overrides. Merge into config.env and rebuild QEMU if the\n")
        f.write("# memory type/form factor below differ from your build, or to apply the subsystem\n")
        f.write("# ids (those need STRONG_SUBSYS_IDS=1 in config.env).\n")
        for k, v in env.items():
            f.write(f'{k}="{v}"\n' if " " in v else f"{k}={v}\n")
    with open(argp, "w") as f:
        f.write("args: " + args + "\n")
    with open(confp, "w") as f:
        for key, value in summary.items():
            if isinstance(value, (str, int)):
                f.write(f"{key.upper()}={shlex.quote(str(value))}\n")
        f.write(f"TOPOLOGY_JSON={shlex.quote(json.dumps(summary['topology'], sort_keys=True))}\n")
        f.write(f"CACHES_JSON={shlex.quote(json.dumps(summary['caches'], sort_keys=True))}\n")
        f.write(f"CPU_ARGS={shlex.quote(args)}\n")
    if a.vmid:
        summary["vmid"] = a.vmid
    with open(jsonp, "w") as f:
        # tools_version lets configvm detect a profile built by an older gen-profile and
        # regenerate it, instead of silently reusing a stale profile.args after a tools update.
        json.dump({"summary": summary, "env": env, "args": args,
                   "tools_version": __version__}, f, indent=2, sort_keys=True)
        f.write("\n")

    print(f"Platform: {summary['platform']} ({summary['kind']}, {a.cpu_source})")
    for key in ("host_vendor", "cpu", "skin", "acpi_oem", "system", "board", "socket",
                "memory", "bios", "mac", "pmu", "tsc"):
        print(f"  {key:9s}: {summary[key]}")
    print(f"\nwrote {envp}, {argp}, {confp} and {jsonp}")
    if tsc_pinned:
        print(
            "\n!! tsc-frequency is PINNED. Two requirements before you use this profile:\n"
            "   1. The host must support hardware TSC scaling, OR its real TSC must already\n"
            "      equal the pinned value. Otherwise KVM traps every RDTSC in the guest,\n"
            "      which is slow AND far more detectable than leaving TSC unpinned.\n"
            "      Check:  dmesg | grep -i 'tsc.*scal'   and   check host CPUID for the\n"
            "      VMX TSC-scaling control (Intel: Skylake-SP+/some client; AMD: Zen+).\n"
            "   2. Live migration to a host with a different TSC rate is NOT supported.\n"
            "   If either is a problem, regenerate without --tsc-pin (the default).")
    elif a.tsc_pin:
        print("\nNote: --tsc-pin was set but this CPU model has no known base clock in\n"
              "      CPU_BASE_HZ, so tsc-frequency was left unpinned (host TSC is used).")
    default_mem = (mem_type == 0x1A and mem_form == DIMM)
    if default_mem:
        print("Memory matches the committed DDR4/DIMM default — profile.args alone is enough "
              "(no rebuild).")
    else:
        print("Memory differs from the committed default — rebuild QEMU with profile.env merged "
              "into config.env for a consistent type-17.")


if __name__ == "__main__":
    main()
