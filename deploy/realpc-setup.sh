#!/usr/bin/env bash
###############################################################################
# realpc-setup.sh - install and update the open realpc build on Proxmox VE 9.
# Repository: DrLingvo/realpc-clean-build
# Script-Version: 2.1.0  (bump on every change to this script)
#
# Modes: check | install | update | configvm | rollback
#   install  First-time full setup: userspace (QEMU host-sensors, OVMF, ACPI) plus the
#            verified prebuilt kvm.ko for the RUNNING kernel. With --vmid N it also stops
#            VM N, skins it (cloak + pinning) and starts it (or asks to reboot, see below).
#   update   Re-run after install: refresh to a release AND repair drift -- reinstall the
#            correct prebuilt kvm.ko for the running kernel. With --vmid N it re-skins and
#            restarts that VM too.
#   configvm Install ACPI files and replace one VM's args line (cloak/pinning). Standalone;
#            install/update already do this when given --vmid.
#   rollback Restore packages, module and VM configs from the state journal.
#
# The kvm.ko is a verified prebuilt built in CI for each supported kernel; nothing is built
# on this host. If no module ships for the running kernel, install/update stop with guidance.
# When a new kvm.ko is staged it activates only after a reboot:
#   --reboot manual  (default) print a loud notice and do NOT start the VM on a stock module;
#   --reboot auto    reboot the host automatically (for CI/CD / unattended runs).
# It is experimental and host-wide. Stop all VMs, disable Secure Boot, keep a way to boot a
# previous kernel.
#
# Release files are downloaded (--download 1) or read from --dir
# (--download 0). Every required file must match that release's SHA256SUMS.
# Use the CONFIG section below or command-line options. Options take priority.
###############################################################################

############################### CONFIG ########################################
CFG_REPO="DrLingvo/realpc-clean-build"
CFG_MODE="check"                          # check|install|update|configvm|rollback
CFG_RELEASE="latest"                      # latest or an exact release tag
CFG_WORKDIR="/root/realpc"                # Downloads, state and rollback backups
CFG_DOWNLOAD=1                            # 1: GitHub; 0: existing files in WORKDIR
CFG_LOG="none"                            # none|normal|debug (file logging only)
CFG_LOGFILE=""                            # Empty: <script directory>/<script name>.log
CFG_VMID=""                               # VM ID install/update/configvm operate on
CFG_YES=0                                 # 1: do not ask for confirmation
CFG_SKIP_DISK_SIZE=0                       # configvm: 1 = skip exact disk-size (TESTING)
CFG_REBOOT="manual"                       # when a new kvm.ko is staged: manual (notice only) | auto (reboot host)
CFG_BACKUP_KEEP=2                         # rollback journal: snapshots to keep per category (older pruned)
CFG_ALLOW_FOREIGN_PKG=1                   # 1: replace a foreign custom pve-qemu/ovmf that
                                          #    cannot be preserved (rollback restores stock);
                                          #    0: refuse unless the exact package can be backed up
CFG_HOST_SENSORS=1                        # configvm: 1 = expose host thermal/RAPL sensors; 0 = off
CFG_PMU=1                                 # configvm: 1 = expose the vPMU; 0 = off
CFG_CLOAK=0                               # configvm: 1 = mark this VM for the patched kvm.ko (cloak); 0 = off.
                                          # Default 0: opt-in per-VM anti-detect. The --cloak flag sets 1.
CFG_DSE=0                                 # configvm: 1 = mark this VM for the patched kvm.ko DSE write-zero
                                          # (zeroes CI!g_CiOptions so an unsigned driver loads). --dse sets 1.
                                          # Needs strong mode (patched kvm.ko) AND HVCI OFF in the guest.
CFG_AST_VGA=0                             # configvm: 1 = attach the ast-vga display device to this VM as a
                                          # realpc-managed args.d fragment (cloak/skin preserved). --ast-vga
                                          # sets 1; --ast-vga-trace sets 1 and enables MMIO tracing.
CFG_AST_VGA_TRACE=0                       # configvm: 1 = ast-vga,trace=on (bring-up/debug only).
                                          #   Needs the kvm.ko installed (strong mode); 0 = normal guest.
CFG_VMVGA=0                               # configvm: 1 = attach the vmvga (VMware SVGA II) display
                                          # device to this VM as a realpc-managed args.d fragment
                                          # (cloak/skin preserved). --vmvga sets 1. 2D path, vmport off.
CFG_STD_GRAPHICS=0                        # configvm: 1 = reset graphics to standard Proxmox: force
                                          # vga=std (Microsoft Basic Display, no guest drivers) and
                                          # drop any managed ast-vga/vmvga display fragments. --std-graphics
                                          # sets 1. Use when GPU work is handled elsewhere.
CFG_SKIN=""                               # configvm: apply a hardware skin. A skins/ name (e.g.
                                          # dell-optiplex-5080) resolved in the VM tools, or a path to a
                                          # realpc-skin-collect.py JSON. Empty = random/platform profile.
CFG_CPU_PM=0                              # configvm: 1 = -overcommit cpu-pm=on (native MWAIT/HLT + APERF/MPERF).
                                          # Default 0: enabled automatically when --affinity pins the VM
                                          #   (cpu-pm needs 1:1 pinning; unpinned it can idle other VMs' cores).
CFG_AFFINITY=""                           # configvm: host CPU list to pin the VM to, e.g. "0-7,8-15" (one
                                          #   socket). Sets Proxmox 'affinity' and turns cpu-pm=on on. Empty = no pin.
CFG_HUGEPAGES=""                          # configvm: back VM memory with hugepages: 2 (2M), 1024 (1G) or any.
                                          #   Host must have them reserved (vm.nr_hugepages) or the VM won't start.
CFG_PIN=0                                 # configvm: 1 = install the realpc-pin post-start hookscript
                                          #   (per-vCPU SMT-pair pinning + emulator off vCPUs + governor=performance;
                                          #   placement only, cores stay shareable so VM density is unchanged).

CFG_AML=(ssdt.aml)                        # WSMT comes from the patched OVMF firmware, not injected
CFG_KERNEL_ASSET="realpc-kernel-tools.tar.gz"
CFG_VM_TOOLS_ASSET="realpc-vm-tools.tar.gz"
CFG_SOURCE_ASSET="SOURCE-COMMIT"

# VM identity is generated from the real host by tools/gen-profile.py.
# No arbitrary CPU SKU or shared hard-coded SMBIOS serial is allowed here.
############################# /CONFIG #########################################

set -uo pipefail

SCRIPT_VERSION="2.1.0"  # shown at startup; bump on every change to this script

SELF="$(readlink -f "$0" 2>/dev/null || echo "$0")"
SELF_DIR="$(dirname "$SELF")"; SELF_NAME="$(basename "$SELF")"; SELF_NAME="${SELF_NAME%.*}"

REPO="$CFG_REPO"; MODE="$CFG_MODE"; RELEASE="$CFG_RELEASE"; WORKDIR="$CFG_WORKDIR"
DOWNLOAD="$CFG_DOWNLOAD"; LOG="$CFG_LOG"; LOGFILE="$CFG_LOGFILE"; VMID="$CFG_VMID"
YES="$CFG_YES"; CPU_MODEL=""; HOST_SOCKET=""; REBOOT_MODE="$CFG_REBOOT"; BACKUP_KEEP="$CFG_BACKUP_KEEP"
VM_TO_START=""   # set by install/update when --vmid is given; started at the end unless a reboot is pending
SKIP_DISK_SIZE="$CFG_SKIP_DISK_SIZE"; ALLOW_FOREIGN_PKG="$CFG_ALLOW_FOREIGN_PKG"
HOST_SENSORS="$CFG_HOST_SENSORS"; PMU_ON="$CFG_PMU"; CLOAK="$CFG_CLOAK"; DSE="$CFG_DSE"; CPU_PM="$CFG_CPU_PM"; SKIN="$CFG_SKIN"
AST_VGA="$CFG_AST_VGA"; AST_VGA_TRACE="$CFG_AST_VGA_TRACE"; VMVGA="$CFG_VMVGA"; STD_GRAPHICS="$CFG_STD_GRAPHICS"
STRONG_REBOOT_REQUIRED=0   # set when kvm.ko was staged (kvm held by kvmgt/other) and needs a reboot
AFFINITY="$CFG_AFFINITY"; HUGEPAGES="$CFG_HUGEPAGES"; PIN="$CFG_PIN"

usage(){
  cat <<'EOF'
Usage: bash realpc-setup.sh [options]

Options:
  --mode M          check|install|update|configvm|rollback
                    install = first-time full setup; update = re-run/upgrade + repair drift.
                    With --vmid, install/update also skin + (re)start that VM in one run.
  --release R       latest or an exact release tag (default: latest)
  --dir D           Work directory (default: /root/realpc)
  --download 0|1    Download release assets or use existing files
  --log LEVEL       none|normal|debug
  --logfile PATH    Log file path
  --vmid N          VM ID install/update/configvm operate on
  --reboot M        auto|manual (default manual): when a new kvm.ko is staged, auto reboots
                    the host (CI/CD); manual prints a notice and leaves the reboot to you
  --socket NAME     Physical host socket override for configvm (for OEM DMI strings)
  --cpu-model NAME  Override the CPU model written by configvm
  --cloak           configvm: mark this VM for the patched kvm.ko (per-VM anti-detect; needs
                    strong mode). Closes KVM/hypervisor interception on this VM only.
  --dse             configvm: mark this VM for the patched kvm.ko DSE write-zero (zeroes
                    CI!g_CiOptions so an unsigned driver loads). Needs strong mode + HVCI OFF.
  --ast-vga         configvm: attach the ast-vga display device to this VM (managed args.d
                    fragment; coexists with cloak/skin, no manual -args editing).
  --ast-vga-trace   configvm: like --ast-vga but with trace=on (logs MMIO register access to
                    the VM's QEMU stderr; bring-up/debug only).
  --vmvga           configvm: attach the vmvga (VMware SVGA II) display device to this VM
                    (managed args.d fragment; coexists with cloak/skin). 2D, vmport off.
  --std-graphics    configvm: reset graphics to standard Proxmox - force vga=std (Microsoft
                    Basic Display, no guest drivers) and drop managed ast-vga/vmvga fragments.
  --skin NAME|PATH  configvm: apply a hardware skin. A skins/ name (e.g. dell-optiplex-5080)
                    or a path to a realpc-skin-collect.py JSON. Sets SMBIOS + ACPI OEM per VM.
  --affinity LIST   configvm: pin the VM to host CPUs (e.g. "0-7,8-15", one socket) and enable
                    cpu-pm=on (native MWAIT/HLT + APERF/MPERF). Without it cpu-pm stays off.
  --hugepages V     configvm: back VM memory with hugepages (2 | 1024 | any); host must reserve them.
  --pin             configvm: install the realpc-pin post-start hookscript (SMT-pair vCPU pinning,
                    emulator off the vCPU cores, governor=performance; cores stay shareable).
  --skip-disk-size  configvm: skip exact real-SSD disk sizing (TESTING; capacity stays a
                    round VM-tell). Lets configvm finish on block storage (LVM-thin).
  --yes, -y         Skip confirmation prompts
  -h, --help        Show this help

The kvm.ko is a verified prebuilt built in CI for each supported kernel. Nothing is built on
this host; if no module ships for the running kernel, install/update stop with guidance to
add that kernel to the CI build matrix.

Recommended first installation (one command):
  bash realpc-setup.sh --mode install --vmid 100 --skip-disk-size --yes

Later (upgrade a release, or after a kernel change -- reinstalls the right kvm.ko and re-skins):
  bash realpc-setup.sh --mode update --vmid 100 --skip-disk-size --yes

Unattended / CI-CD (reboot the host automatically when a new kvm.ko is staged):
  bash realpc-setup.sh --mode update --vmid 100 --skip-disk-size --reboot auto --yes

configvm stays available standalone for a one-off re-skin without touching packages/module.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode) MODE="${2:?missing value for --mode}"; shift 2 ;;
    --release) RELEASE="${2:?missing value for --release}"; shift 2 ;;
    --dir) WORKDIR="${2:?missing value for --dir}"; shift 2 ;;
    --download) DOWNLOAD="${2:?missing value for --download}"; shift 2 ;;
    --log) LOG="${2:?missing value for --log}"; shift 2 ;;
    --logfile) LOGFILE="${2:?missing value for --logfile}"; shift 2 ;;
    --vmid) VMID="${2:?missing value for --vmid}"; shift 2 ;;
    --socket) HOST_SOCKET="${2:?missing value for --socket}"; shift 2 ;;
    --cpu-model) CPU_MODEL="${2:?missing value for --cpu-model}"; shift 2 ;;
    --cloak) CLOAK=1; shift ;;
    --dse) DSE=1; shift ;;
    --ast-vga) AST_VGA=1; shift ;;
    --ast-vga-trace) AST_VGA=1; AST_VGA_TRACE=1; shift ;;
    --vmvga) VMVGA=1; shift ;;
    --std-graphics) STD_GRAPHICS=1; shift ;;
    --skin) SKIN="${2:?missing value for --skin}"; shift 2 ;;
    --reboot) REBOOT_MODE="${2:?missing value for --reboot}"; shift 2 ;;
    --yes|-y) YES=1; shift ;;
    --skip-disk-size) SKIP_DISK_SIZE=1; shift ;;
    --cpu-pm) CPU_PM=1; shift ;;
    --affinity) AFFINITY="${2:?missing value for --affinity}"; shift 2 ;;
    --hugepages) HUGEPAGES="${2:?missing value for --hugepages}"; shift 2 ;;
    --pin) PIN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

WORKDIR="$(readlink -m "$WORKDIR")"
[[ "$VMID" =~ ^[0-9]*$ ]] || { echo "--vmid must be a number" >&2; exit 2; }
[[ "$DOWNLOAD" == 0 || "$DOWNLOAD" == 1 ]] || { echo "--download must be 0 or 1" >&2; exit 2; }
[[ "$REBOOT_MODE" == auto || "$REBOOT_MODE" == manual ]] || { echo "--reboot must be auto or manual" >&2; exit 2; }
[[ "$BACKUP_KEEP" =~ ^[0-9]+$ ]] || { echo "CFG_BACKUP_KEEP must be a number" >&2; exit 2; }
[[ "$LOG" == none || "$LOG" == normal || "$LOG" == debug ]] || { echo "--log must be none, normal or debug" >&2; exit 2; }
[[ -z "$LOGFILE" ]] && LOGFILE="$SELF_DIR/$SELF_NAME.log"
TRANSACTION=0
COMPLETED=0
TRANSACTION_PKGS=0
TRANSACTION_MODULE=0
TRANSACTION_VMID=""
RESOLVED_TAG=""
RESOLVED_COMMIT=""
PRESERVED_ASSET_DIR=""
DPKG_INFO_DIR="${DPKG_INFO_DIR:-/var/lib/dpkg/info}"

c_red=$'\e[31m'; c_grn=$'\e[32m'; c_yel=$'\e[33m'; c_rst=$'\e[0m'
_logw(){ [[ "$LOG" == none ]] && return 0
  [[ "$1" == DEBUG && "$LOG" != debug ]] && return 0
  printf '%s [%s] %s\n' "$(date '+%F %T')" "$1" "$2" >>"$LOGFILE" 2>/dev/null || true; }
ok(){   echo "${c_grn}[ok]${c_rst}   $*"; _logw INFO "$*"; }
info(){ echo "         $*";                _logw INFO "$*"; }
warn(){ echo "${c_yel}[!]${c_rst}    $*";  _logw WARN "$*"; }
err(){  echo "${c_red}[err]${c_rst}  $*" >&2; _logw ERROR "$*"; }
dbg(){  _logw DEBUG "$*"; }
die(){  err "$*"; exit 1; }
confirm(){ [[ "$YES" == 1 ]] && return 0; read -r -p "$1 [y/N] " a; [[ "$a" =~ ^[Yy]$ ]]; }

if [[ "$LOG" != none ]]; then
  : >>"$LOGFILE" 2>/dev/null || { echo "Cannot write log file $LOGFILE"; LOG=none; }
  _logw INFO "=== start: mode=$MODE release=$RELEASE dir=$WORKDIR download=$DOWNLOAD ==="
  echo "Log: $LOG -> $LOGFILE"
fi
[[ "$LOG" == debug ]] && { exec {XFD}>>"$LOGFILE"; export BASH_XTRACEFD=$XFD; set -x; }

need_root(){ [[ $EUID -eq 0 ]] || die "Run this script as root."; }
cpu_vendor(){ case "$(grep -m1 '^vendor_id' /proc/cpuinfo|awk '{print $3}')" in
  GenuineIntel) echo intel;; AuthenticAMD) echo amd;; *) echo unknown;; esac; }
cpu_model(){ grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | sed 's/^ *//'; }
# kernel/kvm-antidetect.py adds this module marker.
mod_is_ours(){ modinfo kvm 2>/dev/null | grep -q '^realpc:'; }

STATE="$WORKDIR/.realpc-state"
PVE_QEMU_DIR="${REALPC_PVE_QEMU_DIR:-/etc/pve/qemu-server}"
HOST_TOOLS_ARGS_D="${REALPC_HOST_TOOLS_ARGS_D:-/etc/pve-host-tools/args.d}"
HOST_TOOLS_LOCK="${REALPC_HOST_TOOLS_LOCK:-/run/lock/pve-host-tools.lock}"
HOST_TOOLS_LOCK_TIMEOUT="${REALPC_HOST_TOOLS_LOCK_TIMEOUT:-60}"
HOST_TOOLS_LOCK_FD=""
st_set(){ mkdir -p "$WORKDIR" || die "Cannot create $WORKDIR"
          grep -v "^$1=" "$STATE" 2>/dev/null >"$STATE.tmp" || true
          echo "$1=$2" >>"$STATE.tmp" || die "Cannot write $STATE.tmp"
          mv "$STATE.tmp" "$STATE" || die "Cannot update $STATE"; dbg "state $1=$2"; }
st_get(){ [[ -f "$STATE" ]] && sed -n "s/^$1=//p" "$STATE" | tail -1; }

# ---- host-tools ownership tags (CONTRACT v2) --------------------------------
# A VM is owned via a Proxmox tag in the ht-* namespace. Identity tags are
# mutually exclusive (ht-realpc XOR ht-osx); modifier tags (ht-vgpu, ht-viogpu)
# stack on top. realpc claims ht-realpc and refuses to re-skin a VM that another
# identity (e.g. ht-osx) already owns. These run inside the host-tools lock the
# calling mode already holds, and preserve every existing tag (ht-* and foreign).
ht_tags(){ qm config "$1" 2>/dev/null | awk -F': ' '/^tags:/{print $2; exit}' | tr ';,' '\n' | sed '/^$/d'; }
ht_identity_of(){ local t; while IFS= read -r t; do case "$t" in
      ht-realpc) echo realpc; return 0 ;; ht-osx) echo osx; return 0 ;; esac
    done < <(ht_tags "$1"); echo ""; }
ht_add_realpc_tag(){ # VMID: add ht-realpc preserving all other tags; idempotent
  local vmid=$1 t; local -a tags=()
  while IFS= read -r t; do [[ -n "$t" ]] && tags+=("$t"); done < <(ht_tags "$vmid")
  for t in "${tags[@]:-}"; do [[ "$t" == ht-realpc ]] && return 0; done
  tags+=("ht-realpc")
  local joined; joined="$(printf '%s;' "${tags[@]}" | sed 's/;$//')"
  qm set "$vmid" --tags "$joined" >/dev/null || die "Cannot write ownership tag ht-realpc on VM $vmid"
}

acquire_host_tools_lock(){
  command -v flock >/dev/null || die "flock is required for host-tools coordination"
  mkdir -p "$(dirname "$HOST_TOOLS_LOCK")" || die "Cannot create the host-tools lock directory"
  exec {HOST_TOOLS_LOCK_FD}>"$HOST_TOOLS_LOCK" \
    || die "Cannot open host-tools lock: $HOST_TOOLS_LOCK"
  flock -w "$HOST_TOOLS_LOCK_TIMEOUT" "$HOST_TOOLS_LOCK_FD" \
    || die "Timed out after ${HOST_TOOLS_LOCK_TIMEOUT}s waiting for $HOST_TOOLS_LOCK"
}

args_fragments(){
  local id=$1 dir="$HOST_TOOLS_ARGS_D/$1" f fragment
  [[ -d "$dir" ]] || return 0
  while IFS= read -r -d '' f; do
    fragment="$(cat "$f")" || die "Cannot read host-tools fragment $f"
    [[ "$fragment" != *$'\n'* && "$fragment" != *$'\r'* ]] \
      || die "Host-tools fragment must contain exactly one args line: $f"
    [[ -n "${fragment// }" ]] && printf ' %s' "$fragment"
  done < <(find "$dir" -maxdepth 1 -type f -name '*.args' -print0 | sort -z)
}

restore_vm_owned_keys(){
  local backup=$1 current=$2 id=$3
  python3 - "$backup" "$current" "$HOST_TOOLS_ARGS_D/$id" <<'PY'
import os
import pathlib
import re
import sys

backup_path, current_path, fragment_dir = map(pathlib.Path, sys.argv[1:])
backup = backup_path.read_text()
current = current_path.read_text()

def main_lines(text):
    lines = text.splitlines(keepends=True)
    end = next((i for i, line in enumerate(lines) if line.startswith("[")), len(lines))
    return lines[:end], lines[end:]

def get(main, key):
    prefix = key + ":"
    return next((line.rstrip("\r\n")[len(prefix):].strip()
                 for line in main if line.startswith(prefix)), None)

def put(main, key, value):
    prefix = key + ":"
    main[:] = [line for line in main if not line.startswith(prefix)]
    if value is not None:
        main.append(f"{key}: {value}\n")

backup_main, _ = main_lines(backup)
current_main, snapshots = main_lines(current)
igd = any(re.match(r"hostpci\d+:", line) and "00:02.0" in line
          for line in current_main)
base = get(backup_main, "args") or ""
base = re.sub(r"(?:^|\s)-set\s+device\.hostpci\d+\."
              r"(?:addr|bus|x-igd-[^\s]+)", "", base).strip()
fragments = []
if fragment_dir.is_dir():
    for path in sorted(fragment_dir.glob("*.args"), key=lambda p: p.name):
        value = path.read_text().strip()
        if value:
            fragments.append(value)
args = " ".join([part for part in [base, *fragments] if part])
put(current_main, "args", args or None)
for key in ("machine", "bios", "localtime", "tablet"):
    put(current_main, key, get(backup_main, key))
if not igd:
    put(current_main, "vga", get(backup_main, "vga"))
result = "".join(current_main + snapshots)
tmp = current_path.with_name(current_path.name + ".realpc-tmp")
tmp.write_text(result)
os.chmod(tmp, current_path.stat().st_mode)
os.replace(tmp, current_path)
PY
}


package_database_healthy(){
  local output
  if ! output="$(dpkg --audit 2>&1)"; then
    printf '%s\n' "$output" >&2
    err "dpkg --audit failed"
    return 1
  fi
  if [[ -n "$output" ]]; then
    printf '%s\n' "$output" >&2
    err "dpkg reports an unfinished or unhealthy package state"
    return 1
  fi
  if ! output="$(apt-get check 2>&1)"; then
    printf '%s\n' "$output" >&2
    err "apt-get check reports broken dependencies"
    return 1
  fi
  return 0
}

restore_package(){
  local pkg=$1 version hold backup actual failed=0
  version="$(st_get "OLD_${pkg}_VERSION")"; hold="$(st_get "OLD_${pkg}_HOLD")"
  backup="$(st_get "OLD_${pkg}_DEB")"
  # Only the exact archived package is eligible. A stock package with the same
  # version is not a safe substitute for a previously installed custom build.
  if [[ -n "$backup" && ! -f "$backup" ]]; then
    err "Package backup is missing: $backup"; backup=""
  fi
  if [[ -n "$backup" && -n "$version" ]]; then
    actual="$(dpkg-deb -f "$backup" Package 2>/dev/null)" || actual=""
    if [[ "$actual" != "$pkg" ]]; then
      err "Package backup has the wrong package name: $backup"; failed=1
    else
      actual="$(dpkg-deb -f "$backup" Version 2>/dev/null)" || actual=""
      if [[ "$actual" != "$version" ]]; then
        err "Package backup has the wrong version: $backup"; failed=1
      else
        # dpkg reinstalls same-version custom packages and ignores APT holds.
        # It never resolves dependencies by upgrading unrelated packages.
        dpkg -i "$backup" || failed=1
      fi
    fi
  else
    err "No exact backup of $pkg=$version; leaving the current package unchanged."
    failed=1
  fi
  if [[ "$hold" == 1 ]]; then apt-mark hold "$pkg" >/dev/null || failed=1
  else apt-mark unhold "$pkg" >/dev/null 2>&1 || failed=1; fi
  return "$failed"
}

rollback(){
  local auto=${1:-0} failed=0
  warn "Rolling back changes..."
  # Automatic rollback only touches changes started by this operation.
  # State from an earlier successful installation is not replayed.
  if [[ "$auto" != 1 || "$TRANSACTION_MODULE" == 1 ]]; then
    local mb mp; mb="$(st_get MODULE_BACKUP)"; mp="$(st_get MODULE_PATH)"
    if [[ -n "$mb" && -f "$mb" && -n "$mp" ]]; then
      local run; run="$(qm list 2>/dev/null|awk '$3=="running"{print $1}')"
      if [[ -z "$run" ]]; then
        rmmod kvm_intel 2>/dev/null||true; rmmod kvm_amd 2>/dev/null||true; rmmod kvm 2>/dev/null||true
        if cp -f "$mb" "$mp" && depmod "$(uname -r)" \
          && update-initramfs -u -k "$(uname -r)" && modprobe "kvm_$(cpu_vendor)"; then
          ok "Restored kvm.ko and initramfs from $mb"
        else err "Could not restore kvm.ko. Restore $mb to $mp manually."; failed=1; fi
      else err "VMs are running; module not restored. Stop them and rerun rollback."; failed=1; fi
    fi
  fi
  local restore_pkgs=0
  if [[ "$auto" == 1 ]]; then
    [[ "$TRANSACTION_PKGS" == 1 ]] && restore_pkgs=1
  elif [[ "$(st_get PKGS)" == "1" ]]; then
    restore_pkgs=1
  fi
  if [[ "$restore_pkgs" == 1 ]]; then
    if [[ "$auto" == 1 ]] || confirm "Restore the original QEMU/OVMF packages from backups?"; then
      restore_package pve-qemu-kvm || failed=1
      restore_package pve-edk2-firmware-ovmf || failed=1
      package_database_healthy || { err "Package database remains unhealthy after rollback"; failed=1; }
      [[ "$failed" == 0 ]] && st_set PKGS 0
    fi
  fi
  local ids id cb cf
  if [[ "$auto" == 1 ]]; then ids="$TRANSACTION_VMID"; else ids="$(st_get CONF_VMS)"; fi
  for id in $ids; do
    cb="$(st_get "CONF_BAK_$id")"; cf="$(st_get "CONF_PATH_$id")"
    if [[ -n "$cb" && -f "$cb" && -n "$cf" ]]; then
      local recorded_sha current_sha
      recorded_sha="$(st_get "CONF_SHA_$id")"
      current_sha="$(sha256sum "$cf" 2>/dev/null | awk '{print $1}')"
      if [[ "$auto" == 1 || -z "$recorded_sha" || "$recorded_sha" == "$current_sha" ]]; then
        cp -f "$cb" "$cf" && ok "Restored VM $id config"           || { err "Could not restore $cf"; failed=1; }
      else
        restore_vm_owned_keys "$cb" "$cf" "$id"           && ok "Restored only realpc-owned keys for VM $id; other tool changes preserved"           || { err "Could not restore realpc-owned keys in $cf"; failed=1; }
      fi
      [[ "$failed" == 0 ]] && st_set "CONF_SHA_$id" ""
    fi
  done
  # Compatibility with old installer state, for explicit manual rollback only.
  if [[ "$auto" != 1 ]]; then
    cb="$(st_get CONF_BAK)"; cf="$(st_get CONF_PATH)"
    if [[ -n "$cb" && -f "$cb" && -n "$cf" ]]; then cp -f "$cb" "$cf" || failed=1; fi
    if [[ "$failed" == 0 ]]; then
      # The previous installed release/mode cannot be reconstructed safely.
      st_set INSTALL_MODE unknown; st_set RELEASE_TAG ""; st_set SOURCE_COMMIT ""; st_set KERNEL_RELEASE ""
    fi
  fi
  if [[ "$failed" == 0 ]]; then ok "Rollback completed successfully."; else err "Rollback completed WITH ERRORS."; fi
  return "$failed"
}

transaction_begin(){
  TRANSACTION=1; COMPLETED=0; TRANSACTION_PKGS=0; TRANSACTION_MODULE=0; TRANSACTION_VMID=""
  trap on_exit EXIT
}
transaction_end(){ COMPLETED=1; TRANSACTION=0; trap - EXIT; }
on_exit(){
  local rc=$?; trap - EXIT
  if [[ "$TRANSACTION" == 1 && "$COMPLETED" == 0 ]]; then
    err "Operation incomplete (exit $rc); starting automatic rollback."
    rollback 1 || true
  fi
  exit "$rc"
}

# Download and verify required files from exactly one release.
dl(){
  local tmp="$2.part"; rm -f "$tmp"; info "Downloading $(basename "$2")"
  if curl -fSL --retry 3 -o "$tmp" "$1" || wget -O "$tmp" "$1"; then
    mv "$tmp" "$2"
  else rm -f "$tmp"; die "Download failed: $1"; fi
}
pick(){ echo "$1" | grep -E "$2" | head -1; }

verify_assets(){
  local dir=$1; shift
  python3 - "$dir" "$@" <<'PY'
import hashlib, pathlib, re, sys
root = pathlib.Path(sys.argv[1])
required = sys.argv[2:]
manifest = {}
try:
    lines = (root / "SHA256SUMS").read_text(encoding="utf-8").splitlines()
except OSError as exc:
    raise SystemExit(f"SHA256SUMS is required: {exc}")
for line in lines:
    match = re.fullmatch(r"([0-9a-fA-F]{64}) [ *](.+)", line)
    if match:
        manifest[pathlib.PurePath(match[2]).name] = match[1].lower()
for name in required:
    expected = manifest.get(name)
    if not expected:
        raise SystemExit(f"SHA256SUMS does not contain required file: {name}")
    path = root / name
    try:
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
    except OSError as exc:
        raise SystemExit(str(exc))
    if actual != expected:
        raise SystemExit(f"SHA256 MISMATCH: {name}")
print(f"SHA-256 verified for {len(required)} required files")
PY
}

preserve_existing_packages(){
  local root="$WORKDIR/.backup/previous-downloads" f
  mkdir -p "$root" || die "Cannot create $root"
  PRESERVED_ASSET_DIR=$(mktemp -d "$root/assets.XXXXXX") \
    || die "Cannot preserve the previous package downloads"
  for f in "$WORKDIR"/pve-qemu-kvm_*_amd64.deb \
           "$WORKDIR"/pve-edk2-firmware-ovmf_*_all.deb; do
    [[ -f "$f" ]] || continue
    cp -a "$f" "$PRESERVED_ASSET_DIR/" || die "Could not preserve $f for rollback"
  done
}

prebuilt_kvm_asset(){ printf 'kvm-%s.ko' "$1"; }
prebuilt_kvm_info_asset(){ printf 'kvm-%s.modinfo' "$1"; }

# The release ships a verified prebuilt kvm.ko per supported kernel. When none matches the
# running kernel there is nothing to install -- nothing is built on this host.
no_prebuilt_for_kernel(){
  local rel=$1
  die "This release has no prebuilt kvm.ko for the running kernel $rel. Supported kernels are built in CI; add $rel to the build matrix (.github/workflows/build.yml) and cut a new release, or boot a kernel this release already ships a module for."
}

fetch_assets(){
  local asset_mode=${1:-$MODE}
  mkdir -p "$WORKDIR" || die "Cannot create $WORKDIR"
  command -v python3 >/dev/null || die "python3 is required"
  if [[ "$DOWNLOAD" == 1 ]]; then
    command -v curl >/dev/null || die "curl is required for the GitHub API"
    [[ "$RELEASE" =~ ^[A-Za-z0-9._-]+$ ]] || die "Invalid release tag: $RELEASE"
    local api="https://api.github.com/repos/$REPO/releases/latest"
    [[ "$RELEASE" != latest ]] && api="https://api.github.com/repos/$REPO/releases/tags/$RELEASE"
    local json; json=$(mktemp)
    curl -fsSL --retry 3 -o "$json" "$api" || die "Could not fetch release metadata for $RELEASE"
    RESOLVED_TAG=$(python3 - "$json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    obj = json.load(handle)
print(obj["tag_name"])
PY
) || { rm -f "$json"; die "Could not parse the release tag"; }
    local urls; urls=$(python3 - "$json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    obj = json.load(handle)
for asset in obj.get("assets", []):
    print(asset["browser_download_url"])
PY
) || { rm -f "$json"; die "Could not parse the release asset list"; }
    rm -f "$json"; [[ -n "$urls" ]] || die "Release $RESOLVED_TAG has no assets"
    info "Release: $RESOLVED_TAG (all assets come from this release)"
    local deb ov sums source_url a u
    deb="$(pick "$urls" '/pve-qemu-kvm_[^/]*_amd64\.deb$')"
    ov="$(pick "$urls" '/pve-edk2-firmware-ovmf_[^/]*_all\.deb$')"
    sums="$(pick "$urls" '/SHA256SUMS$')"
    source_url="$(pick "$urls" "/$CFG_SOURCE_ASSET\$")"
    [[ -n "$deb" && -n "$ov" && -n "$sums" && -n "$source_url" ]] \
      || die "Release is missing QEMU, OVMF, SOURCE-COMMIT or SHA256SUMS"
    preserve_existing_packages
    rm -f "$WORKDIR"/pve-qemu-kvm_*_amd64.deb "$WORKDIR"/pve-edk2-firmware-ovmf_*_all.deb \
      "$WORKDIR/SHA256SUMS" "$WORKDIR/$CFG_KERNEL_ASSET" "$WORKDIR/$CFG_VM_TOOLS_ASSET" "$WORKDIR/$CFG_SOURCE_ASSET" \
      "${CFG_AML[@]/#/$WORKDIR/}"
    dl "$sums" "$WORKDIR/SHA256SUMS"
    dl "$deb" "$WORKDIR/$(basename "$deb")"; dl "$ov" "$WORKDIR/$(basename "$ov")"
    dl "$source_url" "$WORKDIR/$CFG_SOURCE_ASSET"
    u="$(pick "$urls" "/$CFG_VM_TOOLS_ASSET\$")"
    [[ -n "$u" ]] || die "Release is missing $CFG_VM_TOOLS_ASSET"
    dl "$u" "$WORKDIR/$CFG_VM_TOOLS_ASSET"
    for a in "${CFG_AML[@]}"; do
      u="$(pick "$urls" "/$a\$")"; [[ -n "$u" ]] || die "Release is missing $a"
      dl "$u" "$WORKDIR/$a"
    done
    if [[ "$asset_mode" == strong ]]; then
      u="$(pick "$urls" "/$CFG_KERNEL_ASSET\$")"
      [[ -n "$u" ]] || die "Release is missing $CFG_KERNEL_ASSET"
      dl "$u" "$WORKDIR/$CFG_KERNEL_ASSET"
      local rel kvm_asset kvm_info info_url
      rel="$(uname -r)"; kvm_asset="$(prebuilt_kvm_asset "$rel")"
      kvm_info="$(prebuilt_kvm_info_asset "$rel")"
      rm -f "$WORKDIR/$kvm_asset" "$WORKDIR/$kvm_info"
      u="$(pick "$urls" "/${kvm_asset//./\\.}\$")"
      info_url="$(pick "$urls" "/${kvm_info//./\\.}\$")"
      if [[ -n "$u" && -n "$info_url" ]]; then
        dl "$u" "$WORKDIR/$kvm_asset"; dl "$info_url" "$WORKDIR/$kvm_info"
      elif [[ -n "$u" || -n "$info_url" ]]; then
        die "Release has an incomplete prebuilt KVM asset pair for $rel"
      else
        no_prebuilt_for_kernel "$rel"
      fi
    fi
  else
    info "download=0: verifying existing files in $WORKDIR"
    if [[ "$RELEASE" == latest ]]; then RESOLVED_TAG="local"; else RESOLVED_TAG="$RELEASE"; fi
  fi

  local q o required
  q="$(find_one 'pve-qemu-kvm_*_amd64.deb')"; o="$(find_one 'pve-edk2-firmware-ovmf_*_all.deb')"
  required=("$(basename "$q")" "$(basename "$o")" "$CFG_SOURCE_ASSET" "$CFG_VM_TOOLS_ASSET" "${CFG_AML[@]}")
  [[ "$asset_mode" == strong ]] && required+=("$CFG_KERNEL_ASSET")
  verify_assets "$WORKDIR" "${required[@]}" || die "Asset verification failed; no installation performed"
  if [[ "$asset_mode" == strong ]]; then
    local rel kvm_asset kvm_info
    rel="$(uname -r)"; kvm_asset="$(prebuilt_kvm_asset "$rel")"
    kvm_info="$(prebuilt_kvm_info_asset "$rel")"
    if [[ -f "$WORKDIR/$kvm_asset" || -f "$WORKDIR/$kvm_info" ]]; then
      verify_assets "$WORKDIR" "$kvm_asset" "$kvm_info" \
        || die "Prebuilt KVM assets failed SHA-256 verification"
    else
      no_prebuilt_for_kernel "$rel"
    fi
  fi
  RESOLVED_COMMIT="$(tr -d '[:space:]' < "$WORKDIR/$CFG_SOURCE_ASSET")"
  [[ "$RESOLVED_COMMIT" =~ ^[0-9a-fA-F]{40}$ ]] || die "$CFG_SOURCE_ASSET does not contain a full commit SHA"
  ok "All required files passed SHA-256 verification"
}

find_one(){ local m=( "$WORKDIR"/$1 ); [[ -e "${m[0]}" ]] || die "No file matching $1 in $WORKDIR"
  [[ ${#m[@]} -eq 1 ]] || die "Multiple files match $1; keep only one: ${m[*]}"; echo "${m[0]}"; }
# Accept a rollback package only when its payload matches the md5sums recorded
# by dpkg for the installed package. The same version can also be a stock build,
# so a version-only check is not sufficient after a custom realpc installation.
package_backup_matches(){
  local pkg=$1 deb=$2 version=$3 actual root expected rel path entries=0
  [[ -f "$deb" && -f "$DPKG_INFO_DIR/$pkg.md5sums" ]] || return 1
  actual=$(dpkg-deb -f "$deb" Package 2>/dev/null) || return 1
  [[ "$actual" == "$pkg" ]] || return 1
  actual=$(dpkg-deb -f "$deb" Version 2>/dev/null) || return 1
  [[ "$actual" == "$version" ]] || return 1
  mkdir -p "$WORKDIR/.backup/verify" || return 2
  root=$(mktemp -d "$WORKDIR/.backup/verify/${pkg}.XXXXXX") || return 2
  if ! dpkg-deb -x "$deb" "$root" >/dev/null 2>&1; then
    rm -rf "$root"; return 1
  fi
  while read -r expected rel; do
    [[ -z "$expected" && -z "$rel" ]] && continue
    entries=$((entries + 1)); rel=${rel#./}; path="$root/$rel"
    if [[ ! "$expected" =~ ^[0-9a-fA-F]{32}$ || -z "$rel" || "$rel" == /* \
          || "$rel" == .. || "$rel" == ../* || "$rel" == */../* || "$rel" == */.. \
          || ! -f "$path" || -L "$path" ]]; then
      rm -rf "$root"; return 1
    fi
    actual=$(md5sum "$path" | awk '{print $1}')
    if [[ "$actual" != "${expected,,}" ]]; then
      rm -rf "$root"; return 1
    fi
  done < "$DPKG_INFO_DIR/$pkg.md5sums"
  rm -rf "$root"
  (( entries > 0 )) || return 1
  return 0
}

find_verified_package_backup(){
  local pkg=$1 version=$2 old_commit journal_backup candidate rc
  local candidates=()
  journal_backup="$(st_get "OLD_${pkg}_DEB")"
  [[ -n "$journal_backup" ]] && candidates+=("$journal_backup")
  old_commit="$(st_get SOURCE_COMMIT)"
  [[ -n "$old_commit" ]] \
    && candidates+=("$WORKDIR/.backup/installed/$old_commit/${pkg}_"*.deb)
  [[ -n "$PRESERVED_ASSET_DIR" ]] \
    && candidates+=("$PRESERVED_ASSET_DIR/${pkg}_"*.deb)
  for candidate in "${candidates[@]}"; do
    [[ -f "$candidate" ]] || continue
    if package_backup_matches "$pkg" "$candidate" "$version"; then
      printf '%s\n' "$candidate"; return 0
    else
      rc=$?; [[ "$rc" == 1 ]] || return "$rc"
    fi
  done
  return 1
}

backup_packages(){
  local dir="$WORKDIR/.backup/packages" pkg version deb pkgdir candidate rc
  local -A versions holds backups
  mkdir -p "$dir" || die "Cannot create $dir"
  # Prepare and verify both packages before replacing any rollback journal fields.
  for pkg in pve-qemu-kvm pve-edk2-firmware-ovmf; do
    version="$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null)" \
      || die "$pkg is not installed; its original version is unknown"
    versions[$pkg]="$version"
    if apt-mark showhold | grep -qx "$pkg"; then holds[$pkg]=1; else holds[$pkg]=0; fi
    pkgdir=$(mktemp -d "$dir/${pkg}.XXXXXX") || die "Cannot create a package backup directory"
    info "Backing up original $pkg=$version"
    if candidate="$(find_verified_package_backup "$pkg" "$version")"; then
      :
    else
      rc=$?; [[ "$rc" == 1 ]] || die "Could not verify a saved package backup for $pkg"
      candidate=""
    fi
    if [[ -n "$candidate" ]]; then
      cp -a "$candidate" "$pkgdir/" || die "Could not copy the verified backup for $pkg"
    else
      (cd "$pkgdir" && apt-get download -o APT::Sandbox::User=root "$pkg=$version") \
        || die "Could not download backup $pkg=$version; no package changes were made"
    fi
    deb=$(find "$pkgdir" -maxdepth 1 -type f -name "${pkg}_*.deb" | head -1)
    [[ -n "$deb" ]] || die "No .deb backup was created for $pkg"
    if ! package_backup_matches "$pkg" "$deb" "$version"; then
      # The installed package is a custom build (same version string, different bytes) that is
      # not downloadable. We cannot preserve it exactly. By default this tool replaces such a
      # foreign stack, so record the stock $version as the rollback target (a rollback then
      # restores the stock package from the repo). Set CFG_ALLOW_FOREIGN_PKG=0 to refuse instead.
      [[ "$ALLOW_FOREIGN_PKG" == 1 ]] \
        || die "Backup $pkg=$version does not match the installed custom package; no package changes were made (set CFG_ALLOW_FOREIGN_PKG=1 to replace it and roll back to stock)"
      warn "Installed $pkg=$version is a custom build and cannot be preserved; proceeding. A rollback would restore the stock $version from the repo, not the custom build."
    fi
    backups[$pkg]="$deb"
  done
  for pkg in pve-qemu-kvm pve-edk2-firmware-ovmf; do
    st_set "OLD_${pkg}_VERSION" "${versions[$pkg]}"
    st_set "OLD_${pkg}_HOLD" "${holds[$pkg]}"
    st_set "OLD_${pkg}_DEB" "${backups[$pkg]}"
  done
}

record_installed_packages(){
  local q=$1 o=$2 pkg deb version dir
  [[ "$RESOLVED_COMMIT" =~ ^[0-9a-fA-F]{40}$ ]] \
    || die "Cannot archive installed packages without a source commit"
  dir="$WORKDIR/.backup/installed/$RESOLVED_COMMIT"
  mkdir -p "$dir" || die "Cannot create the installed package archive"
  for pkg in pve-qemu-kvm pve-edk2-firmware-ovmf; do
    [[ "$pkg" == pve-qemu-kvm ]] && deb="$q" || deb="$o"
    version="$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null)" \
      || die "Cannot verify the installed $pkg package"
    package_backup_matches "$pkg" "$deb" "$version" \
      || die "Installed $pkg does not match the verified release package; changes will be rolled back"
    cp -a "$deb" "$dir/" || die "Could not archive the installed $deb"
  done
}

install_userspace(){
  local q o; q="$(find_one 'pve-qemu-kvm_*_amd64.deb')"; o="$(find_one 'pve-edk2-firmware-ovmf_*_all.deb')"
  echo "QEMU: $(basename "$q")"; echo "OVMF: $(basename "$o")"
  if ! confirm "Install these packages?"; then info "Canceled by user"; return 2; fi
  info "Checking package database before installation"
  package_database_healthy \
    || die "Package database is unhealthy; no package changes were made"
  backup_packages
  # Record rollback scope before the first package database change.
  st_set PKGS 1; TRANSACTION_PKGS=1
  info "Installing the two verified release packages"
  # dpkg installs exactly these two files (even at the same version, ignoring holds),
  # which APT would skip or refuse. But dpkg does not fetch dependencies: a release
  # package can need a newer library than the host has (e.g. a newer Ceph client lib),
  # which leaves it unconfigured. In that case pull the missing dependencies from the
  # repository and configure. apt touches only the dependency closure; the two release
  # packages stay exactly the files dpkg installed.
  if ! dpkg -i "$q" "$o"; then
    warn "dpkg reported unmet dependencies; resolving them from the repository with apt"
    apt-get update >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get -y -f install \
      || die "Could not resolve package dependencies from the repository; changes will be rolled back. If apt reports a required version (e.g. a newer Ceph library) is unavailable, run 'apt update && apt full-upgrade' first, then retry."
    dpkg -i "$q" "$o" \
      || die "Packages are still unconfigured after resolving dependencies; changes will be rolled back"
  fi
  package_database_healthy \
    || die "Package database is unhealthy after installation; changes will be rolled back"
  apt-mark hold pve-qemu-kvm pve-edk2-firmware-ovmf || die "Could not set apt hold"
  record_installed_packages "$q" "$o"
  ok "Packages installed and held; exact release packages archived for future rollback"
}

record_install_state(){
  local mode=$1 kernel=""
  [[ "$mode" == normal || "$mode" == strong ]] || die "Internal error: invalid install state mode $mode"
  [[ -n "$RESOLVED_TAG" && -n "$RESOLVED_COMMIT" ]] || die "Internal error: unresolved release provenance"
  [[ "$mode" == strong ]] && kernel="$(uname -r)"
  mkdir -p "$WORKDIR" || die "Cannot create $WORKDIR"
  # Commit the four related fields with one rename. A write failure cannot leave
  # a new release tag next to an old mode/kernel record after rollback.
  {
    grep -v -E '^(INSTALL_MODE|RELEASE_TAG|SOURCE_COMMIT|KERNEL_RELEASE|CONTRACT_VERSION)=' "$STATE" 2>/dev/null || true
    printf 'INSTALL_MODE=%s\nRELEASE_TAG=%s\nSOURCE_COMMIT=%s\nKERNEL_RELEASE=%s\nCONTRACT_VERSION=2\n' \
      "$mode" "$RESOLVED_TAG" "$RESOLVED_COMMIT" "$kernel"
  } >"$STATE.tmp" || die "Cannot write $STATE.tmp"
  mv "$STATE.tmp" "$STATE" || die "Cannot update $STATE"
  dbg "state INSTALL_MODE=$mode RELEASE_TAG=$RESOLVED_TAG SOURCE_COMMIT=$RESOLVED_COMMIT KERNEL_RELEASE=$kernel"
}

strong_preflight(){
  need_root
  local vend; vend="$(cpu_vendor)"; [[ "$vend" == unknown ]] && die "Unknown CPU vendor"
  ok "CPU: $vend"
  [[ "$vend" == amd ]] && warn "host-sensors is Intel-only; KVM hypercall changes also apply on AMD"
  command -v mokutil >/dev/null || die "mokutil is required to verify that Secure Boot is disabled"
  local sb; sb="$(mokutil --sb-state 2>/dev/null)" \
    || die "Cannot determine Secure Boot state; disable it in firmware before continuing"
  grep -qi disabled <<<"$sb" || die "Secure Boot is not disabled ($sb); an unsigned module cannot load"
  command -v qm >/dev/null || die "qm was not found; run strong mode on a Proxmox VE host"
  local qm_list run
  qm_list="$(qm list 2>/dev/null)" || die "qm list failed; cannot verify that all VMs are stopped"
  run="$(awk '$3=="running"{print $1}' <<<"$qm_list" | tr '\n' ' ')"
  [[ -n "$run" ]] && die "Stop VMs ($run) and retry; kvm.ko is shared by the whole host"
  mkdir -p "$WORKDIR" || die "Cannot create $WORKDIR"
}

# Housekeeping after a successful install/update. The rollback journal otherwise grows without
# bound (each run adds a package/module/download backup). Keep the newest BACKUP_KEEP entries per
# category, drop previous-downloads and verify scratch entirely, and NEVER remove a path the
# current state journal still points at (the live rollback target).
prune_backups(){
  local base="$WORKDIR/.backup" protected parent entry p n keep="$BACKUP_KEEP"
  [[ -d "$base" ]] || return 0
  protected="$(sed -n 's/^MODULE_BACKUP=//p;s/^OLD_pve-qemu-kvm_DEB=//p;s/^OLD_pve-edk2-firmware-ovmf_DEB=//p' "$STATE" 2>/dev/null)"
  rm -rf -- "$base/previous-downloads" "$base/verify" 2>/dev/null || true
  for parent in "$base/modules" "$base/packages" "$base/installed"; do
    [[ -d "$parent" ]] || continue
    n=0
    while IFS= read -r entry; do
      [[ -z "$entry" ]] && continue
      [[ "$entry" == *"/$RESOLVED_COMMIT" ]] && continue   # current installed/<commit>
      local hit=0
      while IFS= read -r p; do
        [[ -z "$p" ]] && continue
        [[ "$p" == "$entry" || "$p" == "$entry"/* ]] && { hit=1; break; }
      done <<<"$protected"
      [[ "$hit" == 1 ]] && continue                        # live rollback target
      n=$((n+1))
      (( n > keep )) && rm -rf -- "$entry" 2>/dev/null || true
    done < <(ls -1dt "$parent"/* 2>/dev/null)
  done
}

backup_current_module(){
  local rel=${1:-$(uname -r)} cur backup_dir backup
  cur="$(modinfo -n kvm 2>/dev/null)" || die "Cannot resolve the active kvm.ko with modinfo"
  [[ -f "$cur" ]] || die "Active kvm.ko does not exist: $cur"
  backup_dir="$WORKDIR/.backup/modules"; mkdir -p "$backup_dir" || die "Cannot create $backup_dir"
  backup=$(mktemp "$backup_dir/kvm.ko-$rel.XXXXXX") || die "Cannot create a module backup"
  cp -a "$cur" "$backup" || die "Could not back up $cur"
  st_set MODULE_PATH "$cur"; st_set MODULE_BACKUP "$backup"; TRANSACTION_MODULE=1
}

prepare_kernel_tools(){
  mkdir -p "$WORKDIR/kernel" || die "Cannot create $WORKDIR/kernel"
  # This archive is covered by SHA256SUMS. No root code is fetched from main.
  tar --no-same-owner -xzf "$WORKDIR/$CFG_KERNEL_ASSET" -C "$WORKDIR/kernel" \
    || die "Could not unpack verified $CFG_KERNEL_ASSET"
  local f
  for f in kvm-antidetect.py build-kvm.sh install-kvm.sh; do
    [[ -f "$WORKDIR/kernel/$f" ]] || die "Kernel archive is missing $f"
  done
}

module_metadata_value(){ sed -n "s/^$1=//p" "$2" | tail -1; }

verify_prebuilt_module(){
  local mod=$1 metadata=$2 rel current current_vm new_vm config symvers
  local expected actual metadata_vm
  rel="$(uname -r)"
  [[ -s "$mod" && -s "$metadata" ]] || die "Prebuilt KVM module or metadata is missing for $rel"
  new_vm="$(modinfo -F vermagic "$mod" 2>/dev/null)" \
    || die "Cannot read prebuilt module vermagic"
  [[ "$new_vm" == "$rel "* ]] \
    || die "Prebuilt KVM vermagic '$new_vm' does not match running kernel $rel"
  current="$(modinfo -n kvm 2>/dev/null)" || die "Cannot resolve the active kvm.ko with modinfo"
  current_vm="$(modinfo -F vermagic "$current" 2>/dev/null || true)"
  # A kvm.ko from another build (e.g. a different vendor's) may already be installed. That is
  # not a reason to refuse: the module only has to match the RUNNING kernel, which is checked
  # above and enforced by the config/Module.symvers ABI hashes below. So a difference from the
  # currently-installed module is a warning, and we replace it.
  [[ "$new_vm" == "$current_vm" ]] \
    || warn "Installed kvm.ko vermagic (${current_vm:-unknown}) differs from the prebuilt ($new_vm); it will be replaced. The config/Module.symvers ABI match against the running kernel below is the safety gate."
  modinfo "$mod" 2>/dev/null | grep -q '^realpc:' \
    || die "Prebuilt module has no realpc marker; refusing installation"

  config="${REALPC_KERNEL_CONFIG:-/boot/config-$rel}"
  symvers="${REALPC_MODULE_SYMVERS:-/lib/modules/$rel/build/Module.symvers}"
  [[ -s "$config" ]] || die "Running-kernel config is missing: $config"
  [[ -s "$symvers" ]] || die "Running-kernel Module.symvers is missing: $symvers"
  for pair in "REALPC_CONFIG_SHA256:$config" "REALPC_MODULE_SYMVERS_SHA256:$symvers"; do
    local field=${pair%%:*} path=${pair#*:}
    expected="$(module_metadata_value "$field" "$metadata")"
    [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || die "Prebuilt metadata lacks a valid $field"
    actual="$(sha256sum "$path" | awk '{print $1}')"
    [[ "$actual" == "$expected" ]] \
      || die "Prebuilt KVM $field does not match the running kernel ($rel). This module was built for a different kernel ABI; boot a kernel this release ships a module for, or add $rel to the CI build matrix and cut a new release."
  done
  metadata_vm="$(module_metadata_value REALPC_VERMAGIC "$metadata")"
  [[ "$metadata_vm" == "$new_vm" ]] || die "Prebuilt KVM metadata vermagic mismatch"
  expected="$(module_metadata_value REALPC_MODULE_SHA256 "$metadata")"
  actual="$(sha256sum "$mod" | awk '{print $1}')"
  [[ -n "$expected" && "$actual" == "$expected" ]] || die "Prebuilt KVM metadata module hash mismatch"
  ok "Prebuilt KVM matches kernel $rel, vermagic, config and Module.symvers"
}

verify_prebuilt_assets(){
  local rel kvm_asset kvm_info
  rel="$(uname -r)"; kvm_asset="$(prebuilt_kvm_asset "$rel")"
  kvm_info="$(prebuilt_kvm_info_asset "$rel")"
  # Make the running kernel's build tree available before the ABI check below needs it.
  ensure_running_kernel_build_tree
  [[ -f "$WORKDIR/$kvm_asset" && -f "$WORKDIR/$kvm_info" ]] \
    || no_prebuilt_for_kernel "$rel"
  verify_assets "$WORKDIR" "$kvm_asset" "$kvm_info" \
    || die "Prebuilt KVM assets failed SHA-256 verification"
  verify_prebuilt_module "$WORKDIR/$kvm_asset" "$WORKDIR/$kvm_info"
}

install_module_file(){
  local rel=$1 built=$2
  [[ -f "$built" ]] || die "Module not found: $built"
  modinfo "$built" 2>/dev/null | grep -q '^realpc:' \
    || die "Module has no realpc marker; refusing installation"
  # Save the exact module active before this operation. On repeat strong updates
  # this is the previous custom module, not an older stock-only backup.
  backup_current_module "$rel"
  local rc=0
  bash "$WORKDIR/kernel/install-kvm.sh" --yes || rc=$?
  if [[ "$rc" == 10 ]]; then
    # Staged: kvm is held by another module (e.g. kvmgt/GVT-g), so it was written to
    # disk + initramfs and will activate on the next boot. Not a failure; no rollback.
    STRONG_REBOOT_REQUIRED=1
    warn "Patched kvm.ko was STAGED (kvm is held by kvmgt/GVT-g or another module) -- a REBOOT is required to activate cloak. It loads at boot; GVT-g (kvmgt) loads on top."
    return 0
  fi
  [[ "$rc" == 0 ]] || die "kvm.ko installation failed; changes will be rolled back"
  [[ -d /sys/module/kvm ]] || die "KVM is not loaded after installation; changes will be rolled back"
}

ensure_running_kernel_build_tree(){
  # The prebuilt-module ABI check compares the running kernel's Module.symvers against the
  # hash the module was built with. On a host without the kernel headers installed, that file
  # is absent. Install the headers for the RUNNING kernel so the check can run; we do not skip
  # the check. If the matching headers cannot be obtained, fail with clear guidance.
  local rel symvers
  rel="$(uname -r)"
  symvers="${REALPC_MODULE_SYMVERS:-/lib/modules/$rel/build/Module.symvers}"
  [[ -s "$symvers" ]] && return 0
  info "Running-kernel build tree is missing ($symvers); installing headers for $rel"
  apt-get update >/dev/null 2>&1 || true
  apt-get install -y "proxmox-headers-$rel" >/dev/null 2>&1 \
    || apt-get install -y "pve-headers-$rel" >/dev/null 2>&1 || true
  [[ -s "$symvers" ]] || die "Kernel headers for the running kernel $rel are not installed and could not be fetched (tried: apt-get install proxmox-headers-$rel). Run that command manually to see why, or boot a kernel whose headers are installed. The headers are only needed to verify the prebuilt module's ABI against this kernel."
  ok "Installed kernel headers for $rel"
}

prebuilt_install_module(){
  local rel kvm_asset kvm_info built
  rel="$(uname -r)"; kvm_asset="$(prebuilt_kvm_asset "$rel")"
  kvm_info="$(prebuilt_kvm_info_asset "$rel")"
  verify_prebuilt_assets
  warn "Installing the verified prebuilt kvm.ko is EXPERIMENTAL and affects the whole host."
  prepare_kernel_tools
  mkdir -p "$WORKDIR/kernel/out" || die "Cannot create $WORKDIR/kernel/out"
  built="$WORKDIR/kernel/out/kvm.ko"
  cp "$WORKDIR/$kvm_asset" "$built" || die "Could not stage the prebuilt kvm.ko"
  ok "Using prebuilt: $kvm_asset (vermagic $(modinfo -F vermagic "$built"))"
  install_module_file "$rel" "$built"
}

install_selected_module(){ prebuilt_install_module; }

# CHECK
# T4 cloak self-test (host side). A VM is actually cloaked only when BOTH hold: the on-disk kvm.ko
# carries the realpc patch, AND that VM's generated args set the realpc-cloak marker. A mismatch
# (VM marked but module stock, or module patched but VM not marked) is a silent "anti-detection is
# off" footgun, so report it loudly. The in-guest CPUID surface is confirmed separately by
# cloak-selftest.exe run inside the VM.
vm_cloak_marked(){ # $1 = vmid; returns 0 when that VM's args request the cloak
  local vmid="${1:-}"; [[ -n "$vmid" ]] || return 1
  local pargs="$WORKDIR/profiles/$vmid/profile.args"
  { [[ -f "$pargs" ]] && grep -q 'realpc-cloak=on' "$pargs"; } && return 0
  qm config "$vmid" 2>/dev/null | grep -q 'realpc-cloak=on' && return 0
  return 1
}
# True only when the module CURRENTLY LOADED in RAM is our patched one, by matching
# the loaded srcversion against the on-disk patched kvm.ko. on-disk marker alone is
# not enough: a stale stock module can stay resident (e.g. staged install not yet
# rebooted, or initramfs still carrying stock). This is the real cloak gate.
loaded_mod_is_ours(){
  local rel disk ld od
  rel="$(uname -r)"; disk="/lib/modules/$rel/kernel/arch/x86/kvm/kvm.ko"
  [[ -e "$disk.zst" ]] && disk="$disk.zst"; [[ -e "$disk.xz" ]] && disk="$disk.xz"
  [[ -r /sys/module/kvm/srcversion ]] || return 1
  ld="$(cat /sys/module/kvm/srcversion 2>/dev/null || true)"
  od="$(modinfo -F srcversion "$disk" 2>/dev/null || true)"
  [[ -n "$ld" && "$ld" == "$od" ]] && mod_is_ours
}
cloak_report(){
  local disk_ok=0 live_ok=0
  mod_is_ours && disk_ok=1
  loaded_mod_is_ours && live_ok=1
  if [[ -n "${VMID:-}" ]]; then
    if vm_cloak_marked "$VMID"; then
      if [[ "$live_ok" == 1 ]]; then
        ok "Cloak: VM $VMID marked (realpc-cloak=on) and the LOADED kvm.ko is patched -- cloak ACTIVE"
        info "Confirm in-guest: run cloak-selftest.exe inside VM $VMID"
      elif [[ "$disk_ok" == 1 ]]; then
        err "Cloak: VM $VMID marked and patched kvm.ko is on disk, but the LOADED module is stock -- cloak OFF. Reboot the host (staged install), then recheck."
      else
        err "Cloak: VM $VMID marked realpc-cloak=on but kvm.ko is stock -- cloak OFF. Run: --mode update --vmid $VMID (or --mode install for a first setup), then reboot if prompted"
      fi
    else
      echo "Cloak:        VM $VMID is NOT marked for cloak (stock KVM for this guest)"
      [[ "$live_ok" == 1 ]] && info "Enable it with: --mode configvm --vmid $VMID --cloak"
    fi
  elif [[ "$live_ok" == 1 ]]; then
    echo "Cloak:        loaded kvm.ko is patched; pass --vmid N to check a specific VM"
  elif [[ "$disk_ok" == 1 ]]; then
    echo "Cloak:        patched kvm.ko on disk but STOCK module loaded -- reboot to activate"
  else
    echo "Cloak:        stock kvm.ko (no per-VM cloak until you run --mode install/update)"
  fi
}

do_check(){
  echo "--- Status ------------------------------------------------"
  command -v pveversion >/dev/null && echo "PVE:          $(pveversion|head -1)" || warn "pveversion not found; is this a Proxmox node?"
  echo "Kernel:       $(uname -r)"
  echo "CPU:          $(cpu_vendor) / $(cpu_model)"
  echo "QEMU:         $(dpkg-query -W -f='${Version} ${db:Status-Abbrev}' pve-qemu-kvm 2>/dev/null||echo missing)"
  echo "OVMF:         $(dpkg-query -W -f='${Version} ${db:Status-Abbrev}' pve-edk2-firmware-ovmf 2>/dev/null||echo missing)   (hi = held)"
  echo "Install mode: $(st_get INSTALL_MODE || true)"
  echo "Release tag:  $(st_get RELEASE_TAG || true)"
  echo "Built kernel: $(st_get KERNEL_RELEASE || true)"
  if dpkg-query -W pve-qemu-kvm >/dev/null 2>&1; then
    qemu-system-x86_64 -machine none -accel kvm -display none -cpu host,help 2>&1 \
      | grep -qiw host-sensors \
      && echo "host-sensors: available in QEMU" \
      || echo "host-sensors: not confirmed (CPU property query failed or stock QEMU)"
  fi
  mokutil --sb-state >/dev/null 2>&1 && echo "Secure Boot:  $(mokutil --sb-state 2>/dev/null)" || echo "Secure Boot:  unknown"
  if mod_is_ours; then ok "The on-disk kvm.ko has the realpc marker"
  else echo "kvm.ko:       stock or no realpc marker on disk"; fi
  if [[ -d /sys/module/kvm ]]; then
    if loaded_mod_is_ours; then ok "KVM: the LOADED module is the patched kvm.ko"
    else echo "KVM:          module loaded, but it is STOCK (not the patched on-disk kvm.ko) -- reboot/reload needed"; fi
  else echo "KVM:          module not loaded"; fi
  local run; run="$(qm list 2>/dev/null|awk '$3=="running"{print $1}'|tr '\n' ' ')"
  [[ -n "$run" ]] && warn "Running VMs: $run"
  cloak_report
  echo "-----------------------------------------------------------"
}

# NORMAL: userspace fallback/recovery mode.
# There is a single install profile: userspace (QEMU host-sensors, OVMF, ACPI) plus the
# verified prebuilt kvm.ko for the running kernel. The recorded INSTALL_MODE stays "strong"
# for state/rollback compatibility with hosts installed by older versions.

# INSTALL: first-time full setup. With --vmid it also stops, skins and (re)starts that VM.
do_install(){ need_root
  echo "=== INSTALL (userspace + verified prebuilt kvm.ko) ==="
  confirm "Install the patched userspace and the host-wide kvm.ko${VMID:+, then re-skin VM $VMID}?" \
    || die "Aborted; nothing was changed."
  [[ -n "$VMID" ]] && { info "Target VM: $VMID"; info "Stopping VM $VMID..."; qm stop "$VMID" >/dev/null 2>&1 || true; }
  strong_preflight; transaction_begin
  fetch_assets strong
  verify_prebuilt_assets
  install_userspace || { local rc=$?; [[ "$rc" == 2 ]] && { transaction_end; return 0; }; exit "$rc"; }
  install_selected_module
  record_install_state strong
  transaction_end
  ok "Host install complete: release=$RESOLVED_TAG kernel=$(uname -r)."
  prune_backups
  [[ -n "$VMID" ]] && { skin_vm; VM_TO_START="$VMID"; }
}

# UPDATE: re-run after install. Refresh the release AND repair drift -- always reinstall the
# correct prebuilt kvm.ko for the running kernel (so a kernel switch that left stock kvm loaded
# is fixed). With --vmid it also re-skins and restarts that VM.
do_update(){ need_root
  echo "=== UPDATE (refresh release + reinstall the correct kvm.ko for the running kernel) ==="
  [[ -f "$STATE" ]] || die "No installation state at $STATE. Run --mode install once before update."
  local old_tag old_kernel current_kernel
  old_tag="$(st_get RELEASE_TAG)"; old_kernel="$(st_get KERNEL_RELEASE)"; current_kernel="$(uname -r)"
  info "Recorded release: ${old_tag:-unknown}; recorded kernel: ${old_kernel:-unknown}; running kernel: $current_kernel"
  [[ -n "$VMID" ]] && { info "Target VM: $VMID"; info "Stopping VM $VMID..."; qm stop "$VMID" >/dev/null 2>&1 || true; }
  strong_preflight
  fetch_assets strong
  verify_prebuilt_assets
  confirm "Update to $RESOLVED_TAG and install kvm.ko for $current_kernel${VMID:+, then re-skin VM $VMID}?" \
    || { info "Update canceled; no system changes made."; return 0; }
  transaction_begin
  install_userspace || { local rc=$?; [[ "$rc" == 2 ]] && { transaction_end; return 0; }; exit "$rc"; }
  install_selected_module
  record_install_state strong
  transaction_end
  ok "Update complete: release=$RESOLVED_TAG kernel=$current_kernel."
  prune_backups
  [[ -n "$VMID" ]] && { skin_vm; VM_TO_START="$VMID"; }
}

# Re-skin the target VM with the standard anti-detect config: cloak + pinning, block-storage safe.
skin_vm(){
  CLOAK=1; PIN=1; SKIP_DISK_SIZE=1
  info "Re-skinning VM $VMID (cloak + pinning)..."
  configvm
}

generate_host_profile(){
  local tools_dir=$1 profile_dir=$2 id=$3
  local socket_opts=()
  [[ -n "$HOST_SOCKET" ]] && socket_opts=(--socket "$HOST_SOCKET")
  local skin_opts=()
  if [[ -n "$SKIN" ]]; then
    local skin_path="$SKIN"
    # Resolve a bare skins/ name (e.g. dell-optiplex-5080) against the shipped VM tools; else
    # treat $SKIN as a path to a realpc-skin-collect.py JSON.
    if [[ ! -f "$skin_path" ]]; then
      if [[ -f "$tools_dir/skins/$SKIN.json" ]]; then skin_path="$tools_dir/skins/$SKIN.json"
      elif [[ -f "$tools_dir/skins/$SKIN" ]]; then skin_path="$tools_dir/skins/$SKIN"
      else die "Skin not found: '$SKIN' (no such file, and no skins/$SKIN.json in the VM tools)"; fi
    fi
    skin_opts=(--skin "$skin_path")
  fi
  python3 "$tools_dir/gen-profile.py" --cpu-source host --host-vendor "$(cpu_vendor)" \
    --vmid "$id" --seed "$id" --out "$profile_dir" \
    --host-sensors "$HOST_SENSORS" --pmu "$PMU_ON" --cloak "$CLOAK" --realpc-dse "$DSE" --cpu-pm "$CPU_PM" \
    "${socket_opts[@]}" "${skin_opts[@]}" >/dev/null
}

# CONFIGVM: a separate explicit operation; update never calls this function.
configvm(){ need_root
  [[ -n "$VMID" ]] || die "Specify --vmid N"
  local conf="$PVE_QEMU_DIR/${VMID}.conf"; [[ -f "$conf" ]] || die "Missing $conf (create the VM first)"
  # cpu-pm (native MWAIT/HLT + APERF/MPERF) is only safe with 1:1 pinning, so couple it to
  # --affinity: pinning the VM turns cpu-pm on; without a pin we leave it off.
  if [[ -n "$AFFINITY" ]]; then CPU_PM=1
  elif [[ "$CPU_PM" == 1 ]]; then
    warn "cpu-pm requested without --affinity; leaving it off (cpu-pm needs 1:1 pinning)."; CPU_PM=0
  fi
  local a
  for a in "${CFG_AML[@]}"; do [[ -f "$WORKDIR/$a" ]] || die "Missing $WORKDIR/$a; run normal/strong/update first"; done
  verify_assets "$WORKDIR" "$CFG_VM_TOOLS_ASSET" "${CFG_AML[@]}" || die "VM tools or ACPI files failed SHA-256 verification"
  [[ "$(qm status "$VMID" 2>/dev/null)" == *stopped* ]] || die "Stop VM $VMID before configvm"
  # CONTRACT v2: identity is mutually exclusive. Refuse a VM owned by another
  # identity (e.g. ht-osx / macOS) before touching its configuration.
  local vm_owner; vm_owner="$(ht_identity_of "$VMID")"
  [[ -z "$vm_owner" || "$vm_owner" == realpc ]] \
    || die "VM $VMID is owned by ht-$vm_owner (another addon's identity, e.g. macOS); realpc will not re-skin it. Revert that owner first or use a different VM."
  if grep -q '^args:' "$conf" && [[ "$YES" != 1 ]]; then
    confirm "Rebuild the main args line and preserve host-tools fragments?" || { info "Canceled"; return 0; }
  fi
  transaction_begin; TRANSACTION_VMID="$VMID"
  mkdir -p "$WORKDIR/.bak" || die "Cannot create the backup directory"
  local bak; bak=$(mktemp "$WORKDIR/.bak/${VMID}.conf.XXXXXX") || die "Cannot create a config backup"
  cp -a "$conf" "$bak" || die "Could not back up $conf"
  local ids; ids="$(st_get CONF_VMS)"
  [[ " $ids " == *" $VMID "* ]] || st_set CONF_VMS "$ids $VMID"
  st_set "CONF_PATH_$VMID" "$conf"; st_set "CONF_BAK_$VMID" "$bak"; ok "VM config backup: $bak"
  local tools_dir="$WORKDIR/vm-tools" profile_dir="$WORKDIR/profiles/$VMID"
  rm -rf "$tools_dir"; mkdir -p "$tools_dir" "$profile_dir"
  tar --no-same-owner -xzf "$WORKDIR/$CFG_VM_TOOLS_ASSET" -C "$tools_dir" \
    || die "Could not unpack verified VM tools"
  # Regenerate the saved profile when it is missing or was produced by an older gen-profile.
  # Reusing a stale profile.args silently drops new per-VM tells after a tools update.
  local want_ver have_ver=""
  want_ver=$(python3 -I - "$tools_dir/gen-profile.py" <<'PY'
import re, sys
m = re.search(r'__version__\s*=\s*"([^"]+)"', open(sys.argv[1], encoding="utf-8").read())
print(m.group(1) if m else "")
PY
)
  if [[ -f "$profile_dir/profile.json" ]]; then
    have_ver=$(python3 -I - "$profile_dir/profile.json" <<'PY'
import json, sys
try:
    print(json.load(open(sys.argv[1], encoding="utf-8")).get("tools_version", ""))
except Exception:
    print("")
PY
)
  fi
  # Explicit identity overrides (--skin, --cloak, --socket, --cpu-model) must take effect even
  # when the saved profile's tools_version matches, otherwise a stale profile.args is reused and
  # the requested skin/cloak is silently dropped.
  local force_regen=0
  [[ -n "$SKIN" || "$CLOAK" == 1 || "$DSE" == 1 || -n "$HOST_SOCKET" || -n "$CPU_MODEL" || "$CPU_PM" == 1 ]] && force_regen=1
  if [[ "$force_regen" == 1 || ! -f "$profile_dir/profile.json" || "$have_ver" != "$want_ver" ]]; then
    [[ -f "$profile_dir/profile.json" && "$force_regen" != 1 ]] && \
      info "VM profile built by gen-profile ${have_ver:-<unknown>}; tools are ${want_ver:-<unknown>} — regenerating."
    [[ "$force_regen" == 1 ]] && info "Regenerating VM profile for the requested identity options."
    rm -f "$profile_dir"/profile.json "$profile_dir"/profile.env \
          "$profile_dir"/profile.args "$profile_dir"/profile.conf
    generate_host_profile "$tools_dir" "$profile_dir" "$VMID" \
      || die "Could not generate a host-truth profile; verify the host socket or pass --socket explicitly"
  fi
  python3 - "$profile_dir/profile.json" "$(cpu_model)" <<'PY' \
    || die "Saved profile CPU differs from the current host; remove the VM profile and regenerate it"
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    profile = json.load(f)
assert profile["summary"]["cpu_source"] == "host"
assert profile["summary"]["cpu"] == sys.argv[2]
PY
  local skip_flag=""
  if [[ "$SKIP_DISK_SIZE" == 1 ]]; then
    skip_flag="--skip-disk-size"
    info "--skip-disk-size: not resizing disks; disk capacity stays a round VM-tell (TESTING)"
  else
    info "Rounding file-based disks up to the nearest real SSD size (grow-only, thin-safe)..."
    python3 "$tools_dir/vm-config.py" --config "$conf" --vmid "$VMID" --resize-up \
      || die "Disk resize to a real SKU size failed; no configuration was written (try --skip-disk-size to test on block storage)"
    info "Disk growth is not undone by rollback (growing a thin disk is safe and reversible only by you)"
  fi
  # Reset graphics to standard Proxmox: drop any managed display fragments and force vga=std
  # (Microsoft Basic Display, no guest drivers). Done before the args are rebuilt below (so the
  # fragments are gone) and before vga is carried over from the live config (so std sticks).
  # GPU work is handled elsewhere; this is the clean baseline.
  if [[ "$STD_GRAPHICS" == 1 ]]; then
    [[ "$AST_VGA" == 1 || "$VMVGA" == 1 ]] && die "--std-graphics cannot be combined with --ast-vga/--vmvga"
    rm -f "$HOST_TOOLS_ARGS_D/$VMID/60-ast-vga.args" "$HOST_TOOLS_ARGS_D/$VMID/61-vmvga.args"
    qm set "$VMID" --vga std >/dev/null \
      && ok "Graphics reset to standard (vga=std; ast-vga/vmvga fragments removed)" \
      || warn "Could not set vga=std on VM $VMID"
  fi
  # Managed ast-vga attachment: write the device as a realpc-owned args.d fragment so the
  # rebuilt args below pick it up (cloak/skin preserved). Opt-in via --ast-vga/--ast-vga-trace.
  if [[ "$AST_VGA" == 1 ]]; then
    local ast_dir="$HOST_TOOLS_ARGS_D/$VMID"
    mkdir -p "$ast_dir" || die "Cannot create host-tools args dir $ast_dir"
    if [[ "$AST_VGA_TRACE" == 1 ]]; then
      # Log to a file: PVE drops QEMU runtime stderr, so trace=on alone is lost.
      printf -- '-device ast-vga,trace=on,logfile=/var/log/ast-vga-%s.log\n' "$VMID" \
        > "$ast_dir/60-ast-vga.args"
    else
      printf -- '-device ast-vga\n' > "$ast_dir/60-ast-vga.args"
    fi || die "Cannot write ast-vga fragment"
    ok "ast-vga attached via managed fragment $ast_dir/60-ast-vga.args (trace=$AST_VGA_TRACE)"
    [[ "$AST_VGA_TRACE" == 1 ]] && info "ast-vga MMIO trace will be written to /var/log/ast-vga-$VMID.log"
  fi
  # Managed vmvga (VMware SVGA II) attachment: same mechanism as ast-vga. 2D path; vmport is
  # left off (3D/backdoor is a VMware tell). Opt-in via --vmvga.
  if [[ "$VMVGA" == 1 ]]; then
    local vmvga_dir="$HOST_TOOLS_ARGS_D/$VMID"
    mkdir -p "$vmvga_dir" || die "Cannot create host-tools args dir $vmvga_dir"
    printf -- '-device vmvga\n' > "$vmvga_dir/61-vmvga.args" || die "Cannot write vmvga fragment"
    ok "vmvga attached via managed fragment $vmvga_dir/61-vmvga.args (2D, vmport off)"
  fi
  # DSE write-zero opt-in (realpc-dse=on, emitted on the -cpu line by gen-profile). The marker
  # is inert unless the LOADED kvm.ko is our patched one; and under HVCI the zero is a no-op
  # (enforcement is in securekernel/VTL1). Report both so a NO-GO is never mistaken for a bug.
  if [[ "$DSE" == 1 ]]; then
    if loaded_mod_is_ours; then
      ok "DSE: VM $VMID marked (realpc-dse=on) and the LOADED kvm.ko is patched -- DSE write-zero ARMED"
    elif mod_is_ours; then
      err "DSE: VM $VMID marked but the LOADED module is stock -- DSE OFF. Reboot the host (staged install), then recheck."
    else
      err "DSE: VM $VMID marked realpc-dse=on but kvm.ko is stock -- DSE OFF. Run: --mode update --vmid $VMID, then reboot if prompted"
    fi
    warn "DSE requires HVCI/Memory Integrity OFF in the guest (else the zero is a no-op in VTL0)."
    info "After the guest boots, watch host dmesg for 'realpc-dse:' lines (ntoskrnl base, g_CiOptions -> 0)."
  fi
  local rendered; rendered=$(mktemp "$WORKDIR/.bak/${VMID}.rendered.XXXXXX")
  python3 "$tools_dir/vm-config.py" --config "$conf" --profile "$profile_dir/profile.json" \
    --acpi-dir "$WORKDIR" --fragment-args "$(args_fragments "$VMID")" --out "$rendered" $skip_flag \
    || die "VM profile validation failed; no configuration was written"
  python3 "$tools_dir/consistency_lint.py" --config "$rendered" --profile "$profile_dir/profile.json" \
    || die "Cross-layer consistency lint failed; no configuration was written"
  cat "$rendered" > "$conf.realpc-tmp" || die "Could not write the temporary VM configuration"
  chmod --reference="$conf" "$conf.realpc-tmp"; mv "$conf.realpc-tmp" "$conf" \
    || die "Could not activate the VM configuration; rollback will be used"
  ok "Applied host-truth profile, per-disk SATA identities and profile MAC to VM $VMID"
  # CONTRACT v2: claim this VM for realpc (ht-realpc), preserving existing tags.
  ht_add_realpc_tag "$VMID" && ok "VM $VMID ownership tagged ht-realpc (CONTRACT v2)"
  # Pin the VM to host CPUs (enables cpu-pm's native MWAIT/HLT + APERF/MPERF) and/or back it
  # with hugepages. Set via the Proxmox API so the conf stays valid; rollback restores the
  # pre-configvm conf (backed up above), which drops these keys again.
  if [[ -n "$AFFINITY" ]]; then
    qm set "$VMID" --affinity "$AFFINITY" >/dev/null \
      && ok "Pinned VM $VMID to host CPUs $AFFINITY (cpu-pm on)" \
      || warn "Could not set affinity $AFFINITY on VM $VMID"
  fi
  if [[ -n "$HUGEPAGES" ]]; then
    qm set "$VMID" --hugepages "$HUGEPAGES" >/dev/null \
      && ok "VM $VMID memory backed by ${HUGEPAGES} hugepages (host must have them reserved)" \
      || warn "Could not set hugepages=$HUGEPAGES on VM $VMID"
  fi
  # Install the realpc-pin post-start hookscript: per-vCPU SMT-pair pinning, the
  # emulator/iothread threads moved off the vCPU cores, and governor=performance.
  # Placement only (no isolcpus / exclusive reservation), so VM density is unchanged.
  if [[ "$PIN" == 1 ]]; then
    local hook_src="$tools_dir/realpc-pin.sh" snip_dir="/var/lib/vz/snippets"
    if [[ ! -f "$hook_src" ]]; then
      warn "realpc-pin.sh not found in the tools bundle; skipping --pin"
    else
      mkdir -p "$snip_dir"
      install -m 0755 "$hook_src" "$snip_dir/realpc-pin.sh"
      if qm set "$VMID" --hookscript local:snippets/realpc-pin.sh >/dev/null 2>&1; then
        ok "Installed realpc-pin hookscript on VM $VMID (SMT-pair pinning + governor on start)"
      else
        warn "Could not set the hookscript. Enable snippets on a storage, e.g.:"
        warn "  pvesm set local --content iso,vztmpl,backup,snippets"
        warn "then: qm set $VMID --hookscript local:snippets/realpc-pin.sh"
      fi
    fi
  fi
  st_set CONTRACT_VERSION 2
  st_set "CONF_SHA_$VMID" "$(sha256sum "$conf" | awk '{print $1}')"
  info "The gateway and bridge can still observe the generated MAC; this is expected network exposure."
  ok "Done. Start the VM and check sensors with HWiNFO/AIDA64."
  transaction_end
}

# Tests source these functions without running host checks or modifications.
[[ "${REALPC_SETUP_SOURCE_ONLY:-0}" == 1 ]] && return 0

echo "=== realpc-setup.sh  version $SCRIPT_VERSION ==="
do_check; echo
case "$MODE" in
  check) : ;;
  install|update|configvm|rollback)
    need_root
    acquire_host_tools_lock
    case "$MODE" in
      install) do_install ;;
      update) do_update ;;
      configvm) configvm ;;
      rollback) rollback ;;
    esac
    ;;
  *) die "Mode must be check, install, update, configvm or rollback" ;;
esac

# Single place that resolves the staged-kvm.ko reboot and the VM (re)start. A VM is never
# started on a stock module (cloak would be silently OFF), so if a reboot is pending we either
# reboot now (--reboot auto) or print a loud notice and leave the start to after the reboot.
if [[ "${STRONG_REBOOT_REQUIRED:-0}" == 1 ]]; then
  if [[ "$REBOOT_MODE" == auto ]]; then
    echo
    warn "A new kvm.ko was staged and is not active yet. Rebooting now (--reboot auto)."
    [[ -n "$VM_TO_START" ]] && warn "VM $VM_TO_START will come up on boot if its 'onboot' is set; otherwise start it after reboot."
    ok "Rebooting the host to activate the patched kvm.ko..."
    reboot
  else
    echo
    warn "================== REBOOT REQUIRED =================="
    warn "A new kvm.ko was STAGED but is NOT active yet (kvm is held by kvmgt/GVT-g or another module)."
    [[ -n "$VM_TO_START" ]] && warn "VM $VM_TO_START was NOT started: on the current stock module the cloak would be OFF."
    warn "Reboot the host now:   reboot"
    warn "It activates at boot (GVT-g/kvmgt loads on top). After reboot, verify and start:"
    warn "    $0 --mode check"
    [[ -n "$VM_TO_START" ]] && warn "    qm start $VM_TO_START"
    warn "===================================================="
  fi
elif [[ -n "$VM_TO_START" ]]; then
  echo
  info "Starting VM $VM_TO_START (patched kvm.ko is active)..."
  if qm start "$VM_TO_START"; then
    ok "VM $VM_TO_START started; per-VM cloak is active."
  else
    warn "qm start $VM_TO_START failed; start it manually and check with: $0 --mode check"
  fi
fi
