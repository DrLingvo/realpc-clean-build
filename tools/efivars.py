#!/usr/bin/env python3
"""efivars.py - clean up / enroll UEFI Secure Boot keys in an OVMF variable store.

Why: vmaware's nvram() check reads the PKDefault UEFI variable and flags a store whose
platform key is the OVMF/"Red Hat" default; it also flags any variable whose name starts
with "VMM". Proxmox builds a per-VM efidisk from OVMF's default-enrolled VARS, so a stock
VM carries those tells. This tool removes the Secure Boot platform keys (and the *Default
variants, and any VMM* variable) from a VARS store, and can optionally enroll a real
vendor's PK/KEK/db(/dbx) so the store looks like a specific OEM instead.

Two targets, so it works both when preparing a template and for an already-created VM:
  --template FILE   operate on a raw OVMF_VARS .fd (e.g. a provisioning template)
  --efidisk FILE    operate on a VM's efidisk image (qcow2 or raw); stop the VM first

Backed by virt-fw-vars (pip install virt-firmware) and, for efidisk qcow2, qemu-img.
Deleting an absent variable is a no-op, so the strip list is passed unconditionally.
"""

import argparse
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile

__version__ = "1.3.0"  # bump on every change to this script

# ============================== CONFIG ==============================
CONFIG = {
    # Hypervisor-specific UEFI variables to remove. NOTE the active Secure Boot keys
    # PK/KEK/db/dbx are deliberately NOT here: vmaware's nvram() flags their ABSENCE, so they
    # must stay present (use --mode import to (re)enroll a vendor's keys). Removed here are the
    # OVMF/"Red Hat" default-offer variants (the PKDefault "red hat" tell) and QEMU/OVMF vars.
    "REMOVE_VARS": [
        "PKDefault", "KEKDefault", "dbDefault", "dbxDefault",
        "OvmfPlatformConfig", "QemuKernelLoaderFsMedia", "QemuKernelLoaderCb", "KernelOptions",
    ],
    # Any variable whose name starts with one of these is also deleted (vmaware flags VMM*).
    "FLAG_PREFIXES": ["VMM"],
    # Secure Boot need not be enforced (vmaware only wants PK/KEK/db/dbx present), so leave
    # SecureBootEnable alone by default. --disable-secure-boot forces it off when wanted.
    "DISABLE_SECURE_BOOT": False,
    # Owner GUID stamped on certs enrolled by --import (any valid GUID; not a tell on its own).
    "OWNER_GUID": "a0baa8a3-041d-48a8-bc87-c36d121b5e3d",
    # Placeholder SHA256 for dbx presence when the supplied dbx has no X509 (vmaware only needs
    # dbx to exist; its contents are not inspected). sha256("realpc-dbx-placeholder").
    "DBX_PLACEHOLDER_HASH": "ce87d7031103264e805ee5766cbd9c80a7110adc19a4328809d7a380e8f57f53",
    # Directory for efidisk backups (a block-device backup must not land in /dev). Default: cwd.
    "BACKUP_DIR": None,
    # Common name used by --mode generate's self-signed PK (any value; not a tell vmaware checks).
    "GENERATE_CN": "RealPC Platform",
    # External tools.
    "VIRT_FW_VARS": "virt-fw-vars",
    "QEMU_IMG": "qemu-img",
}
# ===================================================================

EFI_CERT_X509_GUID = bytes.fromhex("a159c0a5e494a74a87b5ab155c2bf072")  # a5c059a1-94e4-4aa7-87b5-ab155c2bf072, mixed-endian


def log(msg):
    print(msg, flush=True)


def need(tool):
    if shutil.which(tool) is None:
        sys.exit(f"ERROR: required tool not found: {tool} (pip install virt-firmware / apt install qemu-utils)")


def run(cmd, dry):
    log(("DRY-RUN: " if dry else "run: ") + " ".join(cmd))
    if dry:
        return
    subprocess.run(cmd, check=True)


def enumerate_var_names(path):
    """Return the list of variable names in a VARS store (via --output-json)."""
    with tempfile.NamedTemporaryFile(suffix=".json", delete=False) as tf:
        dump = tf.name
    try:
        subprocess.run([CONFIG["VIRT_FW_VARS"], "-i", path, "--output-json", dump],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        data = json.load(open(dump))
        return [v.get("name", "") for v in data.get("variables", [])]
    except (subprocess.CalledProcessError, ValueError, OSError):
        return []
    finally:
        try:
            os.unlink(dump)
        except OSError:
            pass


def extract_x509_from_esl(path):
    """Extract the first X509 DER certificate from an EFI_SIGNATURE_LIST (.esl).

    Layout: SignatureType GUID(16) | SignatureListSize u32 | SignatureHeaderSize u32 |
    SignatureSize u32 | [SignatureHeader] | signatures[]; each signature = owner GUID(16) +
    SignatureData. For EFI_CERT_X509 the SignatureData is a raw DER certificate.
    """
    if not os.path.exists(path):
        sys.exit(f"ERROR: file not found: {path}")
    blob = open(path, "rb").read()
    off = 0
    while off + 28 <= len(blob):
        sig_type = blob[off:off + 16]
        list_size, hdr_size, sig_size = struct.unpack_from("<III", blob, off + 16)
        if list_size < 28 or off + list_size > len(blob) or sig_size <= 16:
            break
        if sig_type == EFI_CERT_X509_GUID:
            data_off = off + 28 + hdr_size + 16  # skip list header, sig header, owner GUID
            return blob[data_off:data_off + (sig_size - 16)]
        off += list_size
    return None  # no X509 in this siglist (e.g. a dbx of SHA256 hashes)


def cert_arg(path, tmpdir):
    """Return a path virt-fw-vars accepts as an x509 cert. .esl inputs are extracted to DER."""
    if not os.path.exists(path):
        sys.exit(f"ERROR: file not found: {path}")
    if path.lower().endswith(".esl"):
        der = extract_x509_from_esl(path)
        if der is None:
            sys.exit(f"ERROR: no X509 certificate found in {path}")
        out = os.path.join(tmpdir, os.path.basename(path) + ".der")
        open(out, "wb").write(der)
        return out
    return path


def build_identity_ops(src_path):
    """virt-fw-vars delete ops that remove the hypervisor-specific NVRAM vars while leaving the
    active Secure Boot keys (PK/KEK/db/dbx) in place. Deleting an absent var is a no-op."""
    ops = []
    for var in CONFIG["REMOVE_VARS"]:
        ops += ["-d", var]
    for name in enumerate_var_names(src_path):
        if any(name.startswith(p) for p in CONFIG["FLAG_PREFIXES"]):
            ops += ["-d", name]
    if CONFIG["DISABLE_SECURE_BOOT"]:
        ops += ["--set-false", "SecureBootEnable"]
    return ops


def _vfv_help():
    try:
        r = subprocess.run([CONFIG["VIRT_FW_VARS"], "--help"], capture_output=True, text=True)
        return (r.stdout or "") + (r.stderr or "")
    except Exception:
        return ""


def build_import_ops(args, tmpdir):
    ops = []
    guid = CONFIG["OWNER_GUID"]
    if args.pk:
        ops += ["--set-pk", guid, cert_arg(args.pk, tmpdir)]
    for cert in args.kek or []:
        ops += ["--add-kek", guid, cert_arg(cert, tmpdir)]
    for cert in args.db or []:
        ops += ["--add-db", guid, cert_arg(cert, tmpdir)]
    if args.dbx:
        # dbx must be PRESENT (vmaware flags its absence). --set-dbx expects a *signed* dbx
        # update (auth header + timestamp); a plain .esl is not that. Add the esl's X509 via
        # --add-dbx-cert, or if it carries only hashes, guarantee presence with a placeholder
        # hash. A pem/der cert file is passed straight to --add-dbx-cert.
        if not os.path.exists(args.dbx):
            sys.exit(f"ERROR: file not found: {args.dbx}")
        help_txt = _vfv_help()
        if "--add-dbx-cert" not in help_txt and "--add-dbx-hash" not in help_txt:
            sys.exit("ERROR: this virt-fw-vars has no --add-dbx-cert/--add-dbx-hash (dbx). "
                     "Upgrade it: pip install --break-system-packages -U virt-firmware  "
                     "(or drop --dbx; vmaware wants dbx present, so upgrading is preferred).")
        der = None
        if args.dbx.lower().endswith(".esl"):
            der = extract_x509_from_esl(args.dbx)
        else:
            der = args.dbx  # a pem/der cert path
        if der is not None and "--add-dbx-cert" in help_txt:
            if args.dbx.lower().endswith(".esl"):
                out = os.path.join(tmpdir, os.path.basename(args.dbx) + ".dbx.der")
                open(out, "wb").write(der)
                der = out
            ops += ["--add-dbx-cert", guid, der]
        else:
            log(f"note: enrolling a placeholder dbx hash for presence ({args.dbx} has no usable X509 or cert mode unavailable)")
            ops += ["--add-dbx-hash", guid, CONFIG["DBX_PLACEHOLDER_HASH"]]
    if not ops:
        sys.exit("ERROR: import mode needs at least one of --pk/--kek/--db/--dbx")
    return ops


def apply_to_raw(raw_path, ops, dry):
    run([CONFIG["VIRT_FW_VARS"], "--inplace", raw_path] + ops, dry)


def main():
    p = argparse.ArgumentParser(description="Clean up / enroll UEFI Secure Boot keys in an OVMF VARS store.")
    p.add_argument("--version", action="version", version=f"efivars.py version {__version__}")
    p.add_argument("--mode", choices=["identity", "import", "generate"], default="identity",
                   help="identity (remove hypervisor NVRAM vars, keep SB keys present); "
                        "import (identity + enroll vendor PK/KEK/db/dbx from certs/esl); "
                        "generate (identity + --enroll-generate a full self-signed PK/KEK/db + dbx; "
                        "works on older virt-fw-vars, needs no key files)")
    tgt = p.add_mutually_exclusive_group(required=True)
    tgt.add_argument("--template", help="raw OVMF_VARS .fd template to operate on")
    tgt.add_argument("--efidisk", help="VM efidisk image (qcow2 or raw); stop the VM first")
    p.add_argument("-o", "--output", help="output file for --template (default: in place)")
    p.add_argument("--flag-prefixes", help="comma-separated name prefixes to delete (default from CONFIG)")
    p.add_argument("--disable-secure-boot", action="store_true",
                   help="also force SecureBootEnable off (not required; vmaware only wants the keys present)")
    # import options
    p.add_argument("--pk", help="PK cert (pem/der/esl)")
    p.add_argument("--kek", nargs="+", help="KEK cert(s) (pem/der/esl)")
    p.add_argument("--db", nargs="+", help="db cert(s) (pem/der/esl)")
    p.add_argument("--dbx", help="dbx as an .esl (EFI signature list)")
    p.add_argument("--cn", help="common name for --mode generate (default from CONFIG)")
    p.add_argument("--no-backup", action="store_true", help="do not keep a .bak of --efidisk")
    p.add_argument("--dry-run", action="store_true", help="print the commands; change nothing")
    args = p.parse_args()

    log(f"efivars.py version {__version__}")

    if args.flag_prefixes is not None:
        CONFIG["FLAG_PREFIXES"] = [x for x in args.flag_prefixes.split(",") if x]
    if args.disable_secure_boot:
        CONFIG["DISABLE_SECURE_BOOT"] = True

    need(CONFIG["VIRT_FW_VARS"])

    with tempfile.TemporaryDirectory() as tmpdir:
        # identity cleanup always runs (reads the source to enumerate VMM* vars); import adds
        # vendor-key enrollment on top so PK/KEK/db/dbx are present afterwards.
        src = args.template or args.efidisk
        probe = src
        if args.efidisk:
            probe = _raw_view(args.efidisk, tmpdir, dry=args.dry_run) or src
        ops = build_identity_ops(probe)
        if args.mode == "import":
            ops += build_import_ops(args, tmpdir)
        elif args.mode == "generate":
            # --enroll-generate builds a complete self-signed PK + MS KEK/db + dummy dbx in one
            # step; available in older virt-fw-vars, so this needs no key files and no upgrade.
            ops += ["--enroll-generate", args.cn or CONFIG["GENERATE_CN"]]

        if args.template:
            out = args.output or args.template
            cmd = [CONFIG["VIRT_FW_VARS"], "-i", args.template, "-o", out] + ops
            run(cmd, args.dry_run)
            log(f"done: {out}")
        else:
            _apply_to_efidisk(args.efidisk, ops, args.dry_run, args.no_backup, tmpdir)
            log(f"done: {args.efidisk}")


def _qemu_img_format(path):
    out = subprocess.run([CONFIG["QEMU_IMG"], "info", "--output=json", path],
                         check=True, text=True, capture_output=True).stdout
    return json.loads(out).get("format", "raw")


def _raw_view(efidisk, tmpdir, dry):
    """Return a path to a raw copy of the efidisk's varstore (for read-only enumeration)."""
    need(CONFIG["QEMU_IMG"])
    if dry:
        return None
    fmt = _qemu_img_format(efidisk)
    if fmt == "raw":
        return efidisk
    raw = os.path.join(tmpdir, "vars.raw")
    subprocess.run([CONFIG["QEMU_IMG"], "convert", "-O", "raw", efidisk, raw],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return raw


def _apply_to_efidisk(efidisk, ops, dry, no_backup, tmpdir):
    need(CONFIG["QEMU_IMG"])
    if not dry and not no_backup:
        # Back up into a real directory (a block-device path like /dev/pve/... must not get a
        # .bak sibling in /dev). Convert the current varstore to a raw file next to cwd.
        bdir = CONFIG["BACKUP_DIR"] or os.getcwd()
        bak = os.path.join(bdir, os.path.basename(efidisk) + ".bak")
        subprocess.run([CONFIG["QEMU_IMG"], "convert", "-O", "raw", efidisk, bak], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        log(f"backup: {bak}  (restore: qemu-img convert -O raw '{bak}' '{efidisk}')")
    fmt = "raw" if dry else _qemu_img_format(efidisk)
    if fmt == "raw":
        apply_to_raw(efidisk, ops, dry)
        return
    # qcow2: convert out to raw, edit in place, convert back preserving the qcow2 container
    raw = os.path.join(tmpdir, "vars.raw")
    run([CONFIG["QEMU_IMG"], "convert", "-O", "raw", efidisk, raw], dry)
    apply_to_raw(raw, ops, dry)
    run([CONFIG["QEMU_IMG"], "convert", "-O", "qcow2", raw, efidisk], dry)


if __name__ == "__main__":
    main()
