#!/usr/bin/env bash
# Build the prebuilt Strong kvm.ko for ONE kernel in CI. The kernel SOURCE comes from immutable
# Proxmox git commits (pinned in kernel/build-kvm.sh; the Proxmox repo serves no deb-src), patched
# with the Proxmox series, and built in-tree -- the proven path. The exact .config and
# Module.symvers come from the signed proxmox-kernel/headers .deb pair for the kernel. Nothing is
# built on a user's machine; this runs in debian:trixie from the repository root (/kit).
# Env: KREL (e.g. 6.5.13-6-pve) and PKGVER (e.g. 6.5.13-6).
set -euo pipefail
: "${KREL:?set KREL, e.g. 7.0.14-6-pve}"
: "${PKGVER:?set PKGVER, e.g. 7.0.14-6}"

# 6.5 is a PVE 8 (bookworm) kernel; 7.0.x is PVE 9 (trixie). Each suite is signed by its own key.
# The trixie key is SHA-pinned; the bookworm key is fetched over TLS (the real integrity gate is
# the install-time check that .config/Module.symvers match the running host exactly).
case "$KREL" in
  7.0.*-pve) SUITE=trixie;   KEY_URL=https://enterprise.proxmox.com/debian/proxmox-archive-keyring-trixie.gpg; KEY_SHA256=136673be77aba35dcce385b28737689ad64fd785a797e57897589aed08db6e45 ;;
  6.5.*-pve) SUITE=bookworm; KEY_URL=https://enterprise.proxmox.com/debian/proxmox-release-bookworm.gpg;        KEY_SHA256= ;;
  *) echo "Unknown kernel suite for $KREL; add it to ci/container-kvm.sh" >&2; exit 1 ;;
esac

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends \
  ca-certificates curl xz-utils kmod python3 git patch \
  build-essential libelf-dev flex bison bc libssl-dev libdw-dev dwarves >/dev/null

keyring=/usr/share/keyrings/proxmox-archive-keyring.gpg
curl -fL --retry 3 --retry-all-errors "$KEY_URL" -o "$keyring"
if [ -n "$KEY_SHA256" ]; then
  printf '%s  %s\n' "$KEY_SHA256" "$keyring" | sha256sum -c -
fi
cat > /etc/apt/sources.list.d/proxmox.sources <<EOF
Types: deb
URIs: https://download.proxmox.com/debian/pve
Suites: $SUITE
Components: pve-no-subscription
Signed-By: $keyring
EOF
apt-get update

# --- exact signed kernel + headers packages (for .config + Module.symvers) -------------------
pkgs=/tmp/pve-pkgs; rm -rf "$pkgs"; mkdir -p "$pkgs/kernel" "$pkgs/headers" "$pkgs/debs"
( cd "$pkgs/debs" && apt-get download -o APT::Sandbox::User=root \
    "proxmox-kernel-$KREL=$PKGVER" "proxmox-headers-$KREL=$PKGVER" )
kernel_deb=$(find "$pkgs/debs" -maxdepth 1 -name "proxmox-kernel-${KREL}_*.deb" -print -quit)
headers_deb=$(find "$pkgs/debs" -maxdepth 1 -name "proxmox-headers-${KREL}_*.deb" -print -quit)
[ -n "$kernel_deb" ] && [ -n "$headers_deb" ]
[ "$(dpkg-deb -f "$kernel_deb" Version)" = "$PKGVER" ]
[ "$(dpkg-deb -f "$headers_deb" Version)" = "$PKGVER" ]
dpkg-deb -x "$kernel_deb" "$pkgs/kernel"
dpkg-deb -x "$headers_deb" "$pkgs/headers"
config=$(find "$pkgs/kernel" -type f -path "*/boot/config-$KREL" -print -quit)
symvers=$(find "$pkgs/headers" -type f -path "*/usr/src/linux-headers-$KREL/Module.symvers" -print -quit)
[ -s "$config" ]  || { echo "exact kernel config not found" >&2; exit 1; }
[ -s "$symvers" ] || { echo "exact Module.symvers not found" >&2; exit 1; }

# --- build the module in-tree from the pinned, patched git source ----------------------------
export KREL REALPC_FORCE_GIT=1 KERNEL_CONFIG="$config" MODULE_SYMVERS="$symvers"
bash kernel/build-kvm.sh

module=kernel/out/kvm.ko
[ -s "$module" ]
modinfo "$module" | grep -q '^realpc:'
vermagic=$(modinfo -F vermagic "$module")
case "$vermagic" in "$KREL "*) ;; *) echo "Wrong module vermagic: $vermagic" >&2; exit 1;; esac

out=/kit/out; mkdir -p "$out"
asset="$out/kvm-$KREL.ko"; metadata="$out/kvm-$KREL.modinfo"
cp "$module" "$asset"
module_sha256=$(sha256sum "$asset" | awk '{print $1}')
config_sha256=$(sha256sum "$config" | awk '{print $1}')
symvers_sha256=$(sha256sum "$symvers" | awk '{print $1}')
{
  modinfo "$asset"
  printf 'REALPC_KERNEL_RELEASE=%s\n' "$KREL"
  printf 'REALPC_VERMAGIC=%s\n' "$vermagic"
  printf 'REALPC_CONFIG_SHA256=%s\n' "$config_sha256"
  printf 'REALPC_MODULE_SYMVERS_SHA256=%s\n' "$symvers_sha256"
  printf 'REALPC_MODULE_SHA256=%s\n' "$module_sha256"
} > "$metadata"
( cd "$out" && sha256sum "kvm-$KREL.ko" >> SHA256SUMS.kvm )

rm -rf kernel/out
echo "Built: $asset (vermagic $vermagic)"
