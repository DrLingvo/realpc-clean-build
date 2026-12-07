#!/bin/bash
# rebrand-vm3d.sh - produce a rebranded copy of the VMware vm3d (SVGA 3D) WDDM driver so it binds
# to the rebranded vmvga PCI identity and shows a non-VMware card name in the guest.
#
# It edits the INF's hardware IDs and the Device Manager name/vendor strings, and KEEPS the
# CatalogFile directive (the shipped install-signed.ps1 regenerates and self-signs vm3d.cat on
# the guest). The Driver Store IMPORT enforces a signed catalog independently of DSE -- DSE off
# only bypasses the kernel LOAD check -- so a catalog-less package is rejected with 0xE000022F.
# install-signed.ps1 creates a self-signed cert, trusts it (Root + TrustedPublisher), builds and
# signs the catalog, and installs; the .sys then loads via DSE off (no test-signing needed). The
# binaries keep their vm3d* names (a residual on-disk tell); this rebrands the PCI vendor and the
# visible card name only. Device id stays 0x0405 (vm3dmp.sys requires it).
#
# usage:
#   VMVGA_VENDOR_ID=0x1002 VMVGA_DEVICE_ID=0x7777 \
#   VMVGA_SUBSYS_VENDOR=0x1028 VMVGA_SUBSYS_DEVICE=0x7777 \
#   VMVGA_BRAND_NAME="AMD Radeon(TM) Graphics" VMVGA_BRAND_VENDOR="Advanced Micro Devices, Inc." \
#     tools/rebrand-vm3d.sh <extracted-vm3d-dir> <output-dir>
#
# Version: 1.0.0
set -euo pipefail

src=${1:?source vm3d dir}; out=${2:?output dir}
: "${VMVGA_VENDOR_ID:?}" "${VMVGA_DEVICE_ID:?}" "${VMVGA_SUBSYS_VENDOR:?}" "${VMVGA_SUBSYS_DEVICE:?}"
: "${VMVGA_BRAND_NAME:?}" "${VMVGA_BRAND_VENDOR:?}"
[ -f "$src/vm3d.inf" ] || { echo "rebrand-vm3d.sh ERROR: $src/vm3d.inf not found" >&2; exit 1; }

# 0x1002 -> 1002 (4 hex, upper-case) for Windows hardware IDs.
h4(){ printf '%04X' "$(( $1 ))"; }
VEN=$(h4 "$VMVGA_VENDOR_ID"); DEV=$(h4 "$VMVGA_DEVICE_ID")
SVEN=$(h4 "$VMVGA_SUBSYS_VENDOR"); SDEV=$(h4 "$VMVGA_SUBSYS_DEVICE")
SUBSYS="${SDEV}${SVEN}"                      # hardware-ID SUBSYS is <device><vendor>

rm -rf "$out"; mkdir -p "$out"
# Copy every driver file EXCEPT the catalog (it would no longer match the edited INF) and any
# .cab wrapper left over from extraction.
find "$src" -maxdepth 1 -type f ! -iname '*.cat' ! -iname '*.cab' -exec cp {} "$out/" \;
inf="$out/vm3d.inf"

# Edit the INF with literal (not regex) replacements -- hardware IDs contain '&', which sed would
# mis-expand. New hardware ID keeps the exact VEN&DEV&SUBSYS&REV plus a looser VEN&DEV fallback.
VEN="$VEN" DEV="$DEV" SUBSYS="$SUBSYS" NAME="$VMVGA_BRAND_NAME" VENDOR="$VMVGA_BRAND_VENDOR" \
python3 -I - "$inf" <<'PY'
import os, sys
p = sys.argv[1]
t = open(p, encoding="latin-1").read()
ven, dev, subsys = os.environ["VEN"], os.environ["DEV"], os.environ["SUBSYS"]
old = r"PCI\VEN_15AD&DEV_0405&SUBSYS_040515AD&REV_00"
new = (r"PCI\VEN_%s&DEV_%s&SUBSYS_%s&REV_00, PCI\VEN_%s&DEV_%s"
       % (ven, dev, subsys, ven, dev))
if old not in t:
    sys.exit("rebrand-vm3d.sh ERROR: VMware hardware ID not found in INF")
t = t.replace(old, new)
t = t.replace('SVGA = "VMware SVGA 3D"', 'SVGA = "%s"' % os.environ["NAME"])
t = t.replace('CompanyName = "Broadcom Inc."', 'CompanyName = "%s"' % os.environ["VENDOR"])
t = t.replace('DiskID = "VMware Tools"', 'DiskID = "%s Installation Disk"' % os.environ["VENDOR"])
# Cosmetic comment cleanups (ASCII-only substrings, no structural sections touched).
t = t.replace("VMware SVGA 3D Accelerator setup file", "Display adapter setup file")
t = t.replace("Broadcom. All Rights Reserved.", "%s All Rights Reserved." % os.environ["VENDOR"])
t = t.replace('The term "Broadcom" refers to Broadcom Inc and/or its subsidiaries.',
              "Rebranded display adapter driver.")
# CatalogFile is kept: install-signed.ps1 regenerates and self-signs vm3d.cat on the guest.
open(p, "w", encoding="latin-1").write(t)
PY

# Patch the miniport's embedded hardware-id string so vm3dmp.sys accepts the rebranded device.
# The driver looks its own PCI id up in a device->flags/version table wired to VMware's id
# (PCI\VEN_15AD&DEV_0405&SUBSYS_040515AD&REV_00); a non-matching id makes AddDevice return
# STATUS_NOT_SUPPORTED (0xC00000BB). Same-length in-place replace (VEN 4 / DEV 4 / SUBSYS 8 hex).
# The self-signed catalog (install-signed.ps1) then covers the patched binaries; they load via
# DSE off.
VEN="$VEN" DEV="$DEV" SUBSYS="$SUBSYS" python3 -I - "$out" <<'PY'
import os, sys
d = sys.argv[1]
old = "PCI\\VEN_15AD&DEV_0405&SUBSYS_040515AD&REV_00".encode("utf-16le")
new = ("PCI\\VEN_%s&DEV_%s&SUBSYS_%s&REV_00"
       % (os.environ["VEN"], os.environ["DEV"], os.environ["SUBSYS"])).encode("utf-16le")
if len(old) != len(new):
    sys.exit("rebrand-vm3d.sh ERROR: patched hardware-id string length differs")
hits = 0
for fn in ("vm3dmp.sys", "vm3dmp-debug.sys", "vm3dmp-stats.sys"):
    p = os.path.join(d, fn)
    if not os.path.exists(p):
        continue
    b = open(p, "rb").read()
    n = b.count(old)
    if n:
        open(p, "wb").write(b.replace(old, new))
        hits += n
if hits == 0:
    sys.exit("rebrand-vm3d.sh ERROR: VMware hardware-id string not found in any miniport .sys")
print("rebrand-vm3d.sh: patched miniport hardware-id in %d location(s)" % hits)
PY

# Verify the rebrand took: new PCI id present, VMware PCI id gone, catalog gone, and the
# user-visible card name rebranded.
grep -q "VEN_${VEN}&DEV_${DEV}" "$inf" || { echo "rebrand-vm3d.sh ERROR: new hardware ID not written" >&2; exit 1; }
! grep -q 'VEN_15AD&DEV_0405' "$inf" || { echo "rebrand-vm3d.sh ERROR: VMware hardware ID still present" >&2; exit 1; }
grep -q '^CatalogFile' "$inf" || { echo "rebrand-vm3d.sh ERROR: CatalogFile directive missing" >&2; exit 1; }
! grep -q 'SVGA = "VMware' "$inf" || { echo "rebrand-vm3d.sh ERROR: visible name still VMware" >&2; exit 1; }

# Ship the guest-side self-sign + install helper next to the driver.
cp "$(dirname "$0")/install-signed.ps1" "$out/" || { echo "rebrand-vm3d.sh ERROR: install-signed.ps1 not found beside this script" >&2; exit 1; }

echo "rebrand-vm3d.sh: wrote $out (PCI\\VEN_${VEN}&DEV_${DEV}&SUBSYS_${SUBSYS}, name \"${VMVGA_BRAND_NAME}\"; CatalogFile kept -- run install-signed.ps1 on the guest to self-sign + install)"
# Residual internal references (INF section names like [VMware...], and the on-disk vm3d* file
# names) are NOT user-visible and are not read by vmaware; report them for transparency.
resid=$(grep -icE 'vmware|broadcom' "$inf" || true)
echo "rebrand-vm3d.sh: note: $resid residual internal VMware/Broadcom references remain in the INF (section names / comments; not shown in Device Manager)."
