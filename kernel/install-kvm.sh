#!/usr/bin/env bash
# Install the kvm.ko built by build-kvm.sh, with compatibility checks, a backup and a revert.
# EXPERIMENTAL: this replaces kvm.ko for the WHOLE HOST. Stop all VMs first.
# Version: 1.2.0  (bump on every change to this script)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
KREL=$(uname -r)
moddir="/lib/modules/$KREL/kernel/arch/x86/kvm"
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }
VERSION="1.2.0"; echo "install-kvm.sh v$VERSION"

target="$(modinfo -n kvm 2>/dev/null || true)"
case "$target" in
  "$moddir"/kvm.ko*) [ -f "$target" ] || { echo "missing $target" >&2; exit 1; } ;;
  *) echo "cannot resolve the active kvm.ko under $moddir" >&2; exit 1 ;;
esac
backup="$target.realpc-orig"
vendor() {
  case "$(grep -m1 '^vendor_id' /proc/cpuinfo | awk '{print $3}')" in
    GenuineIntel) echo intel;; AuthenticAMD) echo amd;; *) return 1;;
  esac
}
unload_kvm() {
  rmmod kvm_intel 2>/dev/null || true; rmmod kvm_amd 2>/dev/null || true
  if [ -d /sys/module/kvm ]; then rmmod kvm; fi
}
load_kvm() {
  local vend; vend=$(vendor) || { echo "unknown CPU vendor" >&2; return 1; }
  modprobe "kvm_$vend"
  [ -d /sys/module/kvm ] || { echo "kvm did not load" >&2; return 1; }
}
restore() {
  [ -f "$backup" ] || return 1
  unload_kvm || true
  cp -f "$backup" "$target" && depmod "$KREL" && load_kvm
}
no_running_vms() {
  local run; run="$(qm list 2>/dev/null | awk '$3=="running"{print $1}' | tr '\n' ' ')"
  [ -z "$run" ] || { echo "stop running VMs first: $run" >&2; return 1; }
}
# Modules holding kvm other than the base virtualization module (kvm_intel/kvm_amd).
# Any such holder (e.g. kvmgt/GVT-g) makes a live `rmmod kvm` impossible, so we must
# stage the module on disk and activate it on the next boot instead of swapping live.
kvm_extra_holders() {
  local h; [ -d /sys/module/kvm/holders ] || return 0
  for h in /sys/module/kvm/holders/*; do
    [ -e "$h" ] || continue
    case "$(basename "$h")" in kvm_intel|kvm_amd) : ;; *) basename "$h" ;; esac
  done
}
# Write the new module to $target in the compression the current target uses.
write_module_file() {
  local tmp="$target.realpc-new"; rm -f "$tmp"
  case "$target" in
    *.zst) command -v zstd >/dev/null || apt-get install -y --no-install-recommends zstd
           zstd -q -f -o "$tmp" "$mod" ;;
    *.xz)  xz -f -c "$mod" > "$tmp" ;;
    *)     cp -f "$mod" "$tmp" ;;
  esac
  chmod --reference="$target" "$tmp"; chown --reference="$target" "$tmp"
  mv -f "$tmp" "$target"
}

if [ "${1:-}" = --revert ]; then
  [ -f "$backup" ] || { echo "no backup at $backup" >&2; exit 1; }
  no_running_vms
  restore
  update-initramfs -u -k "$KREL"
  echo "restored and loaded original kvm.ko from $backup"
  exit 0
fi

yes=0; [ "${1:-}" = --yes ] && yes=1
mod="$here/out/kvm.ko"
[ -f "$mod" ] || { echo "build it first (kernel/build-kvm.sh): $mod not found" >&2; exit 1; }
modinfo "$mod" 2>/dev/null | grep -q '^realpc:' || { echo "REFUSING: no realpc marker in $mod" >&2; exit 1; }

new_vm="$(modinfo -F vermagic "$mod")"
cur_vm="$(modinfo -F vermagic "$target" 2>/dev/null || true)"
echo "new vermagic: $new_vm"; echo "cur vermagic: ${cur_vm:-<unknown>}"
if [ -n "$cur_vm" ] && [ "$new_vm" != "$cur_vm" ]; then
  # Another build's kvm.ko may already be installed; replacing it is the point. The only hard
  # requirement is that the new module matches the running kernel, enforced right below.
  echo "WARNING: installed kvm.ko vermagic ($cur_vm) differs; replacing it with $new_vm" >&2
fi
case "$new_vm" in "$KREL"*) : ;; *) echo "REFUSING: wrong kernel release" >&2; exit 1 ;; esac
if mokutil --sb-state 2>/dev/null | grep -qi enabled; then
  echo "REFUSING: Secure Boot is enabled" >&2; exit 1
fi
no_running_vms

echo ">>> This replaces kvm.ko for the WHOLE HOST ($KREL). All VMs are affected. <<<"
if [ "$yes" != 1 ]; then
  read -r -p "Proceed? [y/N] " a; [[ "$a" =~ ^[Yy]$ ]] || { echo "aborted"; exit 0; }
fi

# The backup is created before KVM is unloaded. Any later failure restores it automatically.
[ -f "$backup" ] || cp -a "$target" "$backup"

# Staged install: if another module holds kvm (e.g. kvmgt/GVT-g), kvm cannot be
# unloaded, so we cannot swap live. Install to disk + initramfs only and activate on
# reboot: at boot the patched kvm.ko loads from disk and the holder loads on top of
# it. No live unload, no rollback. Exit 10 tells the caller a reboot is required.
extra_holders="$(kvm_extra_holders | tr '\n' ' ' | sed 's/ *$//')"
if [ -n "$extra_holders" ]; then
  echo ">>> kvm is held by: $extra_holders -- cannot live-swap; performing a STAGED install. <<<"
  write_module_file
  depmod "$KREL"; update-initramfs -u -k "$KREL"
  if modinfo "$target" 2>/dev/null | grep -q '^realpc:'; then
    echo "STAGED: patched kvm.ko written to $target (backup: $backup)."
    echo "ACTION: reboot the host to activate it; $extra_holders will load on top."
    echo "Revert: $0 --revert"
    exit 10
  fi
  echo "staged write failed: $target has no realpc marker; restoring" >&2
  cp -f "$backup" "$target"; depmod "$KREL"; update-initramfs -u -k "$KREL" || true
  exit 1
fi

installing=1; success=0
on_exit() {
  rc=$?; trap - EXIT
  if [ "${installing:-0}" = 1 ] && [ "$success" = 0 ]; then
    echo "installation failed; restoring $backup" >&2
    if restore; then
      update-initramfs -u -k "$KREL" || \
        echo "module restored, but initramfs regeneration failed; rerun update-initramfs" >&2
    else
      echo "AUTOMATIC RESTORE FAILED: restore $backup to $target manually" >&2
    fi
  fi
  exit "$rc"
}
trap on_exit EXIT

unload_kvm
write_module_file
depmod "$KREL"; update-initramfs -u -k "$KREL"
load_kvm
if modinfo kvm 2>/dev/null | grep -q '^realpc:'; then
  echo "OK: patched kvm.ko installed; KVM is loaded"
else
  echo "installed module has no realpc marker" >&2; exit 1
fi
success=1; installing=0; trap - EXIT
echo "Revert: $0 --revert   (backup: $backup)"
