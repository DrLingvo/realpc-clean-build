#!/usr/bin/env bash
# Vendor the MINIMAL offline build inputs for one exact Proxmox kernel into vendor/<KREL>/tree:
#   - the Proxmox kernel build/headers tree (usr/src/linux-headers-<KREL>, purpose-built for
#     out-of-tree module builds),
#   - overlaid with the patched kvm sources (arch/x86/kvm + virt/kvm) from apt-get source,
#   - plus .config (from the kernel package) and Module.symvers (from the headers package).
# After this, kernel/build-kvm.sh builds kvm.ko OFFLINE from the repo (REALPC_VENDOR_DIR), with
# no network fetch of kernel sources. Runs in debian:trixie from the repository root (/kit).
#
# Env: KREL (e.g. 6.5.13-6-pve) and PKGVER (e.g. 6.5.13-6) pin the exact signed package pair.
set -euo pipefail
: "${KREL:?set KREL, e.g. 6.5.13-6-pve}"
: "${PKGVER:?set PKGVER, e.g. 6.5.13-6}"
KEYRING_SHA256=136673be77aba35dcce385b28737689ad64fd785a797e57897589aed08db6e45

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends \
  ca-certificates curl xz-utils kmod python3 git patch dpkg-dev >/dev/null

keyring=/usr/share/keyrings/proxmox-archive-keyring.gpg
curl -fL --retry 3 --retry-all-errors \
  https://enterprise.proxmox.com/debian/proxmox-archive-keyring-trixie.gpg \
  -o "$keyring"
printf '%s  %s\n' "$KEYRING_SHA256" "$keyring" | sha256sum -c -
# deb-src is needed so `apt-get source` can fetch the (patched) kernel source.
cat > /etc/apt/sources.list.d/proxmox.sources <<EOF
Types: deb deb-src
URIs: https://download.proxmox.com/debian/pve
Suites: trixie
Components: pve-no-subscription
Signed-By: $keyring
EOF
apt-get update

work=/tmp/realpc-vendor
rm -rf "$work"; mkdir -p "$work/kernel" "$work/headers" "$work/debs" "$work/src"

# --- exact signed kernel + headers packages (config + build tree + Module.symvers) ----------
( cd "$work/debs" && apt-get download \
    "proxmox-kernel-$KREL=$PKGVER" "proxmox-headers-$KREL=$PKGVER" )
kernel_deb=$(find "$work/debs" -maxdepth 1 -name "proxmox-kernel-${KREL}_*.deb" -print -quit)
headers_deb=$(find "$work/debs" -maxdepth 1 -name "proxmox-headers-${KREL}_*.deb" -print -quit)
[ -n "$kernel_deb" ] && [ -n "$headers_deb" ]
[ "$(dpkg-deb -f "$kernel_deb" Version)" = "$PKGVER" ]
[ "$(dpkg-deb -f "$headers_deb" Version)" = "$PKGVER" ]
dpkg-deb -x "$kernel_deb" "$work/kernel"
dpkg-deb -x "$headers_deb" "$work/headers"

config=$(find "$work/kernel" -type f -path "*/boot/config-$KREL" -print -quit)
headers_tree=$(find "$work/headers" -type d -path "*/usr/src/linux-headers-$KREL" -print -quit)
symvers="$headers_tree/Module.symvers"
[ -s "$config" ]        || { echo "exact kernel config not found" >&2; exit 1; }
[ -d "$headers_tree" ]  || { echo "exact headers build tree not found" >&2; exit 1; }
[ -s "$symvers" ]       || { echo "exact Module.symvers not found" >&2; exit 1; }

# --- patched kvm sources (arch/x86/kvm + virt/kvm) ------------------------------------------
# apt-get source on a 3.0 (quilt) package extracts AND applies the Proxmox patch series, so the
# tree is the real patched source. We copy only the kvm subset; nothing is built here.
( cd "$work/src" && apt-get source "proxmox-kernel-$KREL=$PKGVER" )
kvm_mk=$(find "$work/src" -maxdepth 6 -type f -path '*/arch/x86/kvm/Makefile' -print -quit)
[ -n "$kvm_mk" ] || { echo "patched kvm source (arch/x86/kvm/Makefile) not found" >&2; exit 1; }
srctree=${kvm_mk%/arch/x86/kvm/Makefile}
[ -d "$srctree/virt/kvm" ] || { echo "virt/kvm not found in patched source" >&2; exit 1; }

# --- assemble vendor/<KREL>/tree ------------------------------------------------------------
out="/kit/out-vendor/$KREL"
tree="$out/tree"
rm -rf "$out"; mkdir -p "$tree"
cp -a "$headers_tree/." "$tree/"
# Overlay the patched kvm sources the headers tree omits (.c files).
mkdir -p "$tree/arch/x86/kvm" "$tree/virt/kvm"
cp -a "$srctree/arch/x86/kvm/." "$tree/arch/x86/kvm/"
cp -a "$srctree/virt/kvm/." "$tree/virt/kvm/"
cp -a "$config" "$tree/.config"
cp -a "$symvers" "$tree/Module.symvers"

# Human-auditable copy of the patched files the injectors edit (kept as normal git text, not LFS,
# so the Proxmox-patched sources are diffable in the repo).
mkdir -p "$out/kvm-review"
for f in x86.c cpuid.c emulate.c; do
  [ -f "$srctree/arch/x86/kvm/$f" ] && cp -a "$srctree/arch/x86/kvm/$f" "$out/kvm-review/$f"
done

# Provenance: what this tree was vendored from, so it is auditable in-repo.
{
  echo "KREL=$KREL"
  echo "PKGVER=$PKGVER"
  echo "KERNEL_DEB=$(basename "$kernel_deb")"
  echo "HEADERS_DEB=$(basename "$headers_deb")"
  echo "CONFIG_SHA256=$(sha256sum "$config" | awk '{print $1}')"
  echo "MODULE_SYMVERS_SHA256=$(sha256sum "$symvers" | awk '{print $1}')"
  echo "VENDORED_UTC=$(date -u +%FT%TZ)"
} > "$out/VENDOR-META"

echo
echo "Vendored $KREL offline build tree -> out-vendor/$KREL/tree"
du -sh "$tree" 2>/dev/null || true
