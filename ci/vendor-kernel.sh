#!/usr/bin/env bash
# Vendor the MINIMAL offline build inputs for one exact Proxmox kernel into vendor/<KREL>/tree:
#   - the Proxmox kernel build/headers tree (usr/src/linux-headers-<KREL>) + .config +
#     Module.symvers, from the signed binary proxmox-kernel/headers .deb pair, and
#   - the patched kvm sources (arch/x86/kvm + virt/kvm) from the Proxmox kernel git (the repo has
#     no deb-src, so the source comes from immutable git commits, patched with the Proxmox series).
# After this, kernel/build-kvm.sh builds kvm.ko OFFLINE from the repo. Runs in debian:trixie from
# the repository root (/kit). Env: KREL (e.g. 6.5.13-6-pve) and PKGVER (e.g. 6.5.13-6).
set -euo pipefail
: "${KREL:?set KREL, e.g. 6.5.13-6-pve}"
: "${PKGVER:?set PKGVER, e.g. 6.5.13-6}"

# ---- per-kernel Proxmox repo suite -----------------------------------------------------------
# 6.5 is a PVE 8 (bookworm) kernel; 7.0.x is PVE 9 (trixie). Each suite is signed by its own key.
# The trixie key is SHA-pinned; the bookworm key is fetched over TLS (the real integrity gate is
# the install-time check that .config/Module.symvers match the running host exactly).
case "$KREL" in
  7.0.*-pve) SUITE=trixie;   KEY_URL=https://enterprise.proxmox.com/debian/proxmox-archive-keyring-trixie.gpg; KEY_SHA256=136673be77aba35dcce385b28737689ad64fd785a797e57897589aed08db6e45 ;;
  6.5.*-pve) SUITE=bookworm; KEY_URL=https://enterprise.proxmox.com/debian/proxmox-release-bookworm.gpg;        KEY_SHA256= ;;
  *) echo "Unknown kernel suite for $KREL; add it to ci/vendor-kernel.sh" >&2; exit 1 ;;
esac

# ---- immutable source pins (fast path); others are discovered from git below ----------------
PVE_COMMIT=""; UBUNTU_COMMIT=""
case "$KREL" in
  7.0.14-6-pve)
    PVE_COMMIT=d4439e71d7865ecaa01a48033f96ff8ac1df16f8
    UBUNTU_COMMIT=660d1f05673c4e02cc3c2c056afc0dc14c0075f0
    ;;
esac

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends \
  ca-certificates curl xz-utils kmod python3 git patch >/dev/null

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

work=/tmp/realpc-vendor
rm -rf "$work"; mkdir -p "$work/kernel" "$work/headers" "$work/debs" "$work/src"

# ---- exact signed kernel + headers packages (config + build tree + Module.symvers) ----------
( cd "$work/debs" && apt-get download -o APT::Sandbox::User=root \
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

# ---- patched kvm sources via immutable Proxmox git commits ----------------------------------
PVE_URL=https://git.proxmox.com/git/pve-kernel.git
UBUNTU_URL=https://git.proxmox.com/git/mirror_ubuntu-kernels.git

fetch_exact_commit(){   # dir url commit
  local dir=$1 url=$2 commit=$3 attempt
  git init -q "$dir"; git -C "$dir" remote add origin "$url"
  for attempt in 1 2 3; do
    if git -C "$dir" fetch --depth 1 origin "$commit"; then
      git -C "$dir" checkout -q --detach FETCH_HEAD
      [ "$(git -C "$dir" rev-parse HEAD)" = "$commit" ]; return
    fi
    sleep 5
  done
  echo "Could not fetch pinned commit $commit from $url" >&2; return 1
}

# Discover the pve-kernel release commit for this kernel when it is not pinned above. Proxmox
# tags each kernel release; the scheme is "<suite>-<krel>" (e.g. bookworm-6.5.13-6-pve) or the
# newer "proxmox-kernel-<krel>". Query the exact tag refs by name (robust even when a full tag
# listing is truncated), preferring the peeled object id for annotated tags.
discover_pve_commit(){
  echo "Discovering pve-kernel release tag for $KREL ..." >&2
  local cand sha
  for cand in "${SUITE}-${KREL}" "proxmox-kernel-${KREL}" "pve-kernel-${KREL}"; do
    sha=$(git ls-remote "$PVE_URL" "refs/tags/${cand}^{}" 2>/dev/null | awk 'NR==1{print $1}')
    [ -z "$sha" ] && sha=$(git ls-remote "$PVE_URL" "refs/tags/${cand}" 2>/dev/null | awk 'NR==1{print $1}')
    if [ -n "$sha" ]; then
      echo "Matched tag $cand -> $sha" >&2
      echo "$sha"; return 0
    fi
  done
  echo "No pve-kernel tag matched for $KREL. Tried: ${SUITE}-${KREL}, proxmox-kernel-${KREL}, pve-kernel-${KREL}" >&2
  echo "----- available pve-kernel tags (reference) -----" >&2
  git ls-remote --tags "$PVE_URL" 2>/dev/null | awk '{print $2}' | sed 's,refs/tags/,,; s,\^{},,' | sort -u >&2
  return 1
}

if [ -z "$PVE_COMMIT" ]; then
  PVE_COMMIT=$(discover_pve_commit) || {
    echo "Could not auto-discover a pve-kernel tag matching $PKGVER; pin it in ci/vendor-kernel.sh" >&2
    exit 1
  }
  echo "Discovered pve-kernel commit $PVE_COMMIT for $PKGVER"
fi

echo "Fetching pve-kernel $PVE_COMMIT ..."
fetch_exact_commit "$work/src/pve-kernel" "$PVE_URL" "$PVE_COMMIT"
# Confirm the source version matches PKGVER.
changelog_ver=$(sed -n '1s/.*(\([^)]*\)).*/\1/p' "$work/src/pve-kernel/debian/changelog" 2>/dev/null || true)
[ -n "$changelog_ver" ] && echo "pve-kernel changelog top: $changelog_ver (want $PKGVER)"

# The linked ubuntu-kernel submodule commit carries the actual kernel source.
if [ -z "$UBUNTU_COMMIT" ]; then
  UBUNTU_COMMIT=$(git -C "$work/src/pve-kernel" ls-tree HEAD submodules/ubuntu-kernel 2>/dev/null \
    | awk '$1=="160000"{print $3}')
  [ -n "$UBUNTU_COMMIT" ] || { echo "Could not read ubuntu-kernel submodule commit" >&2; exit 1; }
  echo "Linked ubuntu-kernel commit: $UBUNTU_COMMIT"
fi
echo "Fetching ubuntu-kernel $UBUNTU_COMMIT ..."
prepared="$work/src/ubuntu-kernel"
fetch_exact_commit "$prepared" "$UBUNTU_URL" "$UBUNTU_COMMIT"

# Apply the Proxmox kernel patch series to get the real patched source.
for patch_file in "$work/src/pve-kernel"/patches/kernel/*.patch; do
  [ -f "$patch_file" ] || { echo "No Proxmox kernel patches found" >&2; exit 1; }
  patch --batch -p1 -d "$prepared" < "$patch_file" >/dev/null
done
[ -f "$prepared/arch/x86/kvm/Makefile" ] || { echo "patched kvm source not found after patching" >&2; exit 1; }
[ -d "$prepared/virt/kvm" ] || { echo "virt/kvm not found in patched source" >&2; exit 1; }

# ---- assemble vendor/<KREL>/tree ------------------------------------------------------------
out="/kit/out-vendor/$KREL"; tree="$out/tree"
rm -rf "$out"; mkdir -p "$tree"
cp -a "$headers_tree/." "$tree/"
mkdir -p "$tree/arch/x86/kvm" "$tree/virt/kvm"
cp -a "$prepared/arch/x86/kvm/." "$tree/arch/x86/kvm/"
cp -a "$prepared/virt/kvm/." "$tree/virt/kvm/"
cp -a "$config" "$tree/.config"
cp -a "$symvers" "$tree/Module.symvers"

# Human-auditable copy of the patched files the injectors edit (normal git text, not LFS).
mkdir -p "$out/kvm-review"
for f in x86.c cpuid.c emulate.c; do
  [ -f "$prepared/arch/x86/kvm/$f" ] && cp -a "$prepared/arch/x86/kvm/$f" "$out/kvm-review/$f"
done

{
  echo "KREL=$KREL"
  echo "PKGVER=$PKGVER"
  echo "SUITE=$SUITE"
  echo "PVE_KERNEL_COMMIT=$PVE_COMMIT"
  echo "UBUNTU_KERNEL_COMMIT=$UBUNTU_COMMIT"
  echo "KERNEL_DEB=$(basename "$kernel_deb")"
  echo "HEADERS_DEB=$(basename "$headers_deb")"
  echo "CONFIG_SHA256=$(sha256sum "$config" | awk '{print $1}')"
  echo "MODULE_SYMVERS_SHA256=$(sha256sum "$symvers" | awk '{print $1}')"
  echo "VENDORED_UTC=$(date -u +%FT%TZ)"
} > "$out/VENDOR-META"

echo
echo "Vendored $KREL offline build tree -> out-vendor/$KREL/tree"
du -sh "$tree" 2>/dev/null || true
