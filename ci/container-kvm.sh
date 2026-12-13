#!/usr/bin/env bash
# Build the prebuilt Strong kvm.ko for ONE kernel, OFFLINE, from the vendored-in-repo source
# tree vendor/<KREL>/tree (see ci/vendor-kernel.sh). No kernel source is fetched here; only the
# build toolchain is installed from the base image. Runs in debian:trixie from the repository
# root (/kit). No host module is installed. Env: KREL (e.g. 7.0.14-6-pve).
set -euo pipefail
: "${KREL:?set KREL, e.g. 7.0.14-6-pve}"
[ -d "vendor/$KREL/tree" ] || {
  echo "vendor/$KREL/tree is missing. Run the vendor-kernel workflow for $KREL first" >&2
  exit 1
}

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends \
  build-essential libelf-dev flex bison bc libssl-dev libdw-dev dwarves kmod python3 git patch >/dev/null

# build-kvm.sh picks up vendor/<KREL>/tree via REALPC_VENDOR_DIR, applies the injectors and
# builds kvm.ko with no network access to kernel sources.
export KREL REALPC_VENDOR_DIR="$PWD/vendor"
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
# The installer re-derives these from the running host's config/Module.symvers; they match the
# vendored ones because both come from the same signed proxmox-kernel/headers package version.
config_sha256=$(sha256sum "vendor/$KREL/tree/.config" | awk '{print $1}')
symvers_sha256=$(sha256sum "vendor/$KREL/tree/Module.symvers" | awk '{print $1}')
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
echo "Built offline: $asset (vermagic $vermagic)"
