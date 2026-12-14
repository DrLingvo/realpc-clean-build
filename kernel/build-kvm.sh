#!/bin/bash
# Build an open kvm.ko with the anti-detection changes from kvm-antidetect.py.
# On PVE the default inputs come from the exact running kernel. CI may override KREL,
# KERNEL_CONFIG and MODULE_SYMVERS with a signed Proxmox kernel/headers package pair.
# The installer verifies all three identities again before installing a prebuilt module.
#
# EXPERIMENTAL. This replaces a core kernel module. Keep the backup this script makes and
# know how to boot a previous kernel before you load the result. CI builds are not boot tests.
#
# usage (as root on the PVE host):
#   KSRC=/path/to/kernel/source ./build-kvm.sh      # if you already have matching source
#   ./build-kvm.sh                                   # tries apt-get source for this kernel
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
KREL=${KREL:-$(uname -r)}              # e.g. 7.0.14-6-pve
echo "Target kernel: $KREL"

apt-get install -y --no-install-recommends build-essential libelf-dev flex bison bc \
  libssl-dev libdw-dev dwarves git patch >/dev/null

# Fetch only immutable full commits. Never build root-running code from a moving branch.
fetch_exact_commit(){
  local dir=$1 url=$2 commit=$3 attempt
  git init -q "$dir"
  git -C "$dir" remote add origin "$url"
  for attempt in 1 2 3; do
    if git -C "$dir" fetch --depth 1 origin "$commit"; then
      git -C "$dir" checkout -q --detach FETCH_HEAD
      [ "$(git -C "$dir" rev-parse HEAD)" = "$commit" ]
      return
    fi
    sleep 5
  done
  echo "Could not fetch pinned commit $commit from $url" >&2
  return 1
}

fetch_pinned_source(){
  local pve_commit ubuntu_commit
  case "$KREL" in
    7.0.14-6-pve)
      pve_commit=d4439e71d7865ecaa01a48033f96ff8ac1df16f8
      ubuntu_commit=660d1f05673c4e02cc3c2c056afc0dc14c0075f0
      ;;
    6.5.13-6-pve)
      pve_commit=d38aa1f095731cd7af52abad78fe131f55660dba
      ubuntu_commit=262b099bd0e4cd21d7196abfeadb0fa2bc3512d6
      ;;
    *) return 1 ;;
  esac

  local root="/usr/src/realpc-kernel-$KREL"
  local pve_dir="$root/pve-kernel"
  local marker="$root/.source-ready"
  local prepared="$root/ubuntu-kernel"
  if [ -f "$marker" ] && [ -d "$prepared/.git" ] \
    && grep -Fxq "PVE_KERNEL_COMMIT=$pve_commit" "$marker" \
    && grep -Fxq "UBUNTU_KERNEL_COMMIT=$ubuntu_commit" "$marker" \
    && [ "$(git -C "$prepared" rev-parse HEAD 2>/dev/null)" = "$ubuntu_commit" ] \
    && [ -f "$root/.pristine/x86.c" ] && [ -f "$root/.pristine/cpuid.c" ]; then
    KSRC=$prepared
    cp "$root/.pristine/x86.c" "$KSRC/arch/x86/kvm/x86.c"
    cp "$root/.pristine/cpuid.c" "$KSRC/arch/x86/kvm/cpuid.c"
    echo "Kernel source: cached pinned Proxmox source in $KSRC"
    return
  fi

  rm -rf -- "$root"
  mkdir -p "$pve_dir" "$prepared"
  echo "Fetching pve-kernel commit $pve_commit..."
  fetch_exact_commit "$pve_dir" https://git.proxmox.com/git/pve-kernel.git "$pve_commit"
  local linked
  linked=$(git -C "$pve_dir" ls-tree HEAD submodules/ubuntu-kernel | awk '$1 == "160000" {print $3}')
  [ "$linked" = "$ubuntu_commit" ] || {
    echo "pve-kernel links ubuntu-kernel $linked, expected $ubuntu_commit" >&2
    return 1
  }
  echo "Fetching ubuntu-kernel commit $ubuntu_commit..."
  fetch_exact_commit "$prepared" https://git.proxmox.com/git/mirror_ubuntu-kernels.git "$ubuntu_commit"

  local upstream
  upstream=$(awk '/^VERSION =/{v=$3} /^PATCHLEVEL =/{p=$3} /^SUBLEVEL =/{s=$3}
    END{print v "." p "." s}' "$prepared/Makefile")
  [ "$upstream" = "${KREL%%-*}" ] || {
    echo "Pinned source is Linux $upstream, running kernel is $KREL" >&2
    return 1
  }
  sed -i "s/^EXTRAVERSION.*/EXTRAVERSION = -${KREL#*-}/" "$prepared/Makefile"
  grep -Fxq "EXTRAVERSION = -${KREL#*-}" "$prepared/Makefile"

  local patch_file
  for patch_file in "$pve_dir"/patches/kernel/*.patch; do
    [ -f "$patch_file" ] || { echo "No Proxmox kernel patches found" >&2; return 1; }
    echo "Applying Proxmox patch $(basename "$patch_file")"
    patch --batch -p1 -d "$prepared" < "$patch_file"
  done
  mkdir -p "$root/.pristine"
  cp "$prepared/arch/x86/kvm/x86.c" "$root/.pristine/x86.c"
  cp "$prepared/arch/x86/kvm/cpuid.c" "$root/.pristine/cpuid.c"
  printf 'PVE_KERNEL_COMMIT=%s\nUBUNTU_KERNEL_COMMIT=%s\n' \
    "$pve_commit" "$ubuntu_commit" > "$marker"
  KSRC=$prepared
}

# --- offline: build from the vendored-in-repo source tree for $KREL (no network) ---------
# REALPC_VENDOR_DIR points at the repo's vendor/ directory. vendor/<KREL>/tree is a prepared,
# ready-to-build source tree (Proxmox headers build tree overlaid with the patched kvm sources
# under arch/x86/kvm + virt/kvm, plus .config and Module.symvers). This is what makes the build
# reproducible and offline -- nothing is fetched. The pinned-git / apt-get source paths below
# remain only as a fallback for a kernel that has not been vendored yet.
if [ -z "${KSRC:-}" ] && [ -n "${REALPC_VENDOR_DIR:-}" ] && [ -d "$REALPC_VENDOR_DIR/$KREL/tree" ]; then
  vsrc="$REALPC_VENDOR_DIR/$KREL"
  work="/usr/src/realpc-vendor-$KREL"
  echo "Kernel source: vendored (offline) in $vsrc/tree"
  rm -rf -- "$work"; mkdir -p "$work"
  cp -a "$vsrc/tree/." "$work/"
  KSRC="$work"
  # Prefer the vendored config/Module.symvers so the ABI matches exactly, without /boot or /lib.
  [ -z "${KERNEL_CONFIG:-}" ] && [ -s "$work/.config" ] && KERNEL_CONFIG="$work/.config"
  [ -z "${MODULE_SYMVERS:-}" ] && [ -s "$work/Module.symvers" ] && MODULE_SYMVERS="$work/Module.symvers"
  # The Proxmox headers tree is already prepared for external module builds, so skip the heavy
  # (and source-tree-dependent) `make prepare modules_prepare`.
  REALPC_PREPARED=1
fi

# --- locate kernel source matching $KREL ------------------------------------------------
if [ -z "${KSRC:-}" ]; then
  pkg="proxmox-kernel-${KREL}"
  srcdir="/usr/src/kernel-src-$KREL"
  mkdir -p "$srcdir"; cd "$srcdir"
  echo "Fetching source for $pkg..."
  if [ "${REALPC_FORCE_GIT:-0}" != 1 ] && apt-get source "$pkg"; then
    found=$(find "$srcdir" -maxdepth 6 -type f -path '*/arch/x86/kvm/Makefile' -print -quit)
    [ -n "$found" ] || { echo "apt source completed but no KVM Makefile was found" >&2; exit 1; }
    KSRC=${found%/arch/x86/kvm/Makefile}
  else
    echo "Using immutable Proxmox git commits..."
    if ! fetch_pinned_source; then
      cat >&2 <<EOF
Could not obtain exact source for $KREL.
Pass KSRC=/path to a matching prepared kernel source tree. The automatic git fallback
currently has verified pins only for 7.0.14-6-pve; other kernels require apt deb-src.
EOF
      exit 1
    fi
  fi
fi
[ -f "$KSRC/arch/x86/kvm/Makefile" ] || { echo "no kvm source under KSRC=$KSRC" >&2; exit 1; }
echo "Kernel source: $KSRC"

# --- configure the tree to match the running kernel -------------------------------------
cd "$KSRC"
if [ -n "${KERNEL_CONFIG:-}" ]; then
  [ -s "$KERNEL_CONFIG" ] || { echo "KERNEL_CONFIG is missing or empty: $KERNEL_CONFIG" >&2; exit 1; }
  # In offline mode KERNEL_CONFIG is already $KSRC/.config; don't copy a file onto itself.
  [ "$KERNEL_CONFIG" -ef .config ] || cp "$KERNEL_CONFIG" .config
elif [ -f "/boot/config-$KREL" ]; then
  cp "/boot/config-$KREL" .config
elif [ -f "/lib/modules/$KREL/build/.config" ]; then
  cp "/lib/modules/$KREL/build/.config" .config
else
  echo "no /boot/config-$KREL; using the tree's default config" >&2
  make defconfig
fi
# Keep the exact version suffix so vermagic matches ("-pve", etc.). A prepared git
# tree is intentionally dirty after Proxmox/realpc patches. Exporting an empty
# LOCALVERSION also suppresses the '+' that scripts/setlocalversion adds to git trees.
export LOCALVERSION=
if [ "${REALPC_PREPARED:-0}" = 1 ]; then
  # Offline: the Proxmox headers tree is already fully configured (its .config and
  # include/config are final). olddefconfig would re-parse the whole Kconfig hierarchy, which the
  # headers package does not ship (e.g. Documentation/Kconfig), so skip it. The exact-kernel
  # guarantee is the vendored config/Module.symvers plus the post-build vermagic==KREL check.
  echo "offline: using the prepared headers-tree config as-is (no olddefconfig/kernelrelease)"
else
  scripts/config --set-str LOCALVERSION "" >/dev/null 2>&1 || true
  scripts/config --disable LOCALVERSION_AUTO >/dev/null 2>&1 || true
  make olddefconfig >/dev/null
  built_release=$(make -s kernelrelease)
  [ "$built_release" = "$KREL" ] || {
    echo "source/config kernelrelease is '$built_release', running kernel is '$KREL'" >&2
    echo "refusing to build against a different kernel source or LOCALVERSION" >&2; exit 1
  }
fi

# vermagic alone is not an ABI check when CONFIG_MODVERSIONS is enabled. Reuse the exact
# running kernel's symbol CRCs instead of silently building a module that cannot load.
if scripts/config --state MODVERSIONS 2>/dev/null | grep -qx y; then
  symvers="${MODULE_SYMVERS:-/lib/modules/$KREL/build/Module.symvers}"
  [ -s "$symvers" ] || {
    echo "CONFIG_MODVERSIONS=y, but $symvers is missing" >&2
    echo "install the exact proxmox-headers-$KREL package or provide its Module.symvers" >&2
    exit 1
  }
  [ "$symvers" -ef Module.symvers ] || cp "$symvers" Module.symvers
fi

# --- choose where the kvm sources to patch+build live ----------------------------------
# In-tree (full source): patch and build arch/x86/kvm inside $KSRC.
# Offline (Proxmox headers tree): build as a TRUE external module from a dir OUTSIDE $KSRC, so
# kbuild runs in external-module mode and does NOT trigger the in-tree prepare/archprepare/
# archscripts chain (relocs, objtool, resolve_btfids), whose sources the headers package omits.
# The headers tree is the kernel ($srctree) providing the prepared config + prebuilt host tools;
# $KSRC/virt/kvm (overlaid at vendor time) supplies Makefile.kvm that the kvm Makefile includes.
if [ "${REALPC_PREPARED:-0}" = 1 ]; then
  EXT=/usr/src/realpc-kvmext-$KREL
  rm -rf -- "$EXT"; mkdir -p "$EXT/arch/x86" "$EXT/virt"
  cp -a "$KSRC/arch/x86/kvm" "$EXT/arch/x86/"   # module sources ($(KVM)=../../../virt/kvm -> $EXT/virt/kvm)
  cp -a "$KSRC/virt/kvm" "$EXT/virt/"
  KVMSRC="$EXT/arch/x86/kvm"
else
  KVMSRC="arch/x86/kvm"
fi

# --- apply the open anti-detection edits -----------------------------------------------
python3 -I "$here/kvm-antidetect.py" "$KVMSRC/x86.c"

# realpc Build B: per-VM DSE write-zero (locate + zero CI!g_CiOptions). Always compiled in;
# inert unless a VM carries the realpc-dse marker. Must run after kvm-antidetect.py (it anchors
# on functions that script also touches). See kernel/kvm-dse.py.
python3 -I "$here/kvm-dse.py" "$KVMSRC/x86.c"

# Optional, experimental: CPUID VM-exit jitter (off by default). Even when built in it stays
# inert until an operator sets the realpc_cpuid_jitter module parameter. See
# tests/timing_tests/jitter_report.py for exactly what it defeats (naive low-variance
# detectors only) and its latency cost.
if [ "${VM_EXIT_JITTER:-0}" = "1" ]; then
  echo "VM_EXIT_JITTER=1: adding the opt-in CPUID jitter hook"
  python3 -I "$here/kvm-cpuid-jitter.py" "$KVMSRC/cpuid.c"
fi

# --- build just the kvm modules --------------------------------------------------------
if [ "${REALPC_PREPARED:-0}" = 1 ]; then
  # The headers tree ships a prepared config (include/config/auto.conf and
  # include/generated/autoconf.h) but can lack include/config/auto.conf.cmd. Without that marker
  # kbuild runs 'syncconfig', which re-parses the full Kconfig hierarchy the headers package does
  # not ship (Documentation/Kconfig, ...). Provide the marker and make the generated config
  # artifacts newer than .config so kbuild treats the config as up to date and skips syncconfig.
  mkdir -p include/config include/generated
  # Timestamp policy: the headers tree ships prebuilt host tools (arch/x86/tools/relocs,
  # tools/objtool, tools/bpf/resolve_btfids) but not their sources. Make the config INPUTS older
  # than everything so kbuild never considers those prebuilt tools stale and tries to rebuild
  # them from missing sources. Keep auto.conf.cmd present and newer than .config so syncconfig
  # (which would re-parse the absent Kconfig hierarchy) is skipped.
  touch -d '2000-01-01 00:00:00' .config \
    include/config/auto.conf include/generated/autoconf.h include/generated/rustc_cfg 2>/dev/null || true
  : > include/config/auto.conf.cmd
  touch -d '2000-01-02 00:00:00' include/config/auto.conf.cmd 2>/dev/null || true
  # Build only the host tools the external module build needs: fixdep, modpost (link stage) and
  # genksyms (MODVERSIONS symbol versions during compile). 'make scripts' is too broad on a
  # headers tree -- it also builds sorttable/selinux host tools whose sources (tools/be_byteshift.h,
  # classmap.h) the headers package omits. The per-directory targets pull only their own deps.
  make -j"$(nproc)" scripts_basic
  make -j"$(nproc)" scripts/mod/ scripts/genksyms/
  # External-module build (M outside the tree) -> no prepare/archscripts; uses the prepared tree.
  make -j"$(nproc)" -C "$KSRC" M="$KVMSRC" modules
  built_ko="$KVMSRC/kvm.ko"
else
  make prepare modules_prepare -j"$(nproc)"
  make -j"$(nproc)" M=arch/x86/kvm
  built_ko="arch/x86/kvm/kvm.ko"
fi

out="$here/out"; mkdir -p "$out"
cp "$built_ko" "$out/kvm.ko"
echo
echo "Built: $out/kvm.ko"
echo "vermagic: $(modinfo -F vermagic "$out/kvm.ko")"
echo "running : $KREL  (these must match before you load it)"
echo "Install with kernel/install-kvm.sh (makes a backup and reloads)."
