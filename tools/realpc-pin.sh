#!/usr/bin/env bash
# realpc-pin — Proxmox hookscript: CPU-topology pinning for lower timing tells.
#
# What it does on VM start (post-start phase):
#   * detects the host CPU layout dynamically — vendor, SMT on/off, last-level-
#     cache (L3) domains, Intel hybrid P/E split, NUMA nodes — nothing hardcoded;
#   * pins each vCPU thread onto a real SMT-sibling pair inside ONE cache domain,
#     so the guest's cores share one L3 (lower, steadier memory latency);
#   * moves the QEMU emulator and iothread threads OFF the vCPU threads, so house-
#     keeping work does not land on a core a latency-sensitive vCPU is using;
#   * sets the host CPU governor to performance (steadier TSC/APERF, less jitter).
#
# What it deliberately does NOT do: it never isolcpus/offlines or EXCLUSIVELY
# reserves cores. The pin is placement only — other VMs may still schedule on the
# same threads — so turning it on does not cap how many VMs the host can run.
# On an over-subscribed host the gain is smaller (neighbours add jitter), but it
# never reduces VM density. That is the intended trade for a shared host.
#
# Scope: this reduces TSC/QPC-cost and the scheduling jitter tail. It does NOT
# remove the per-CPUID VM-exit latency — on Intel that is an architectural wall
# (see DETECTION-MATRIX). AMD's cpuid-passthrough trick is out of scope here.
#
# Install on a VM:
#   cp realpc-pin.sh /var/lib/vz/snippets/realpc-pin.sh   # or any snippets dir
#   chmod +x /var/lib/vz/snippets/realpc-pin.sh
#   qm set <vmid> --hookscript local:snippets/realpc-pin.sh
# Proxmox then calls:  realpc-pin.sh <vmid> <phase>
# (realpc-setup.sh --mode configvm --vmid N --pin does all of this for you.)
#
# Test the plan without a running VM:
#   realpc-pin.sh --plan <nvcpu> [--sysroot /path/to/fake/sys]
set -uo pipefail

############################### CONFIG ########################################
RP_VERSION="1.1.0"                 # shown at startup; bump on every change
RP_SET_GOVERNOR=1                  # 1: set host scaling_governor=performance
RP_PIN_HELPERS=1                   # 1: move emulator+iothread threads off vCPUs
RP_LOG="/var/log/realpc-pin.log"   # append a line per run (host side)
# Where to start the guest's cores. Empty = auto-pick the domain with the most
# L3 (on hybrid Intel: the P-cores). Set a primary-core id to force a domain.
RP_CORE_BASE=""
############################# /CONFIG #########################################

SYSROOT="/sys"                     # overridden by --plan --sysroot for testing

log() { printf '%s realpc-pin %s: %s\n' "$(date '+%F %T')" "$RP_VERSION" "$*"; }

# --- topology helpers (read from $SYSROOT so they are testable offline) -------
cpu_dirs() { ls -d "$SYSROOT"/devices/system/cpu/cpu[0-9]* 2>/dev/null; }

# Primary thread of each physical core, with its L3 id and size, sorted by L3.
# Echoes "l3id coreid l3sizeK" per primary thread.
primaries() {
    local d c first l3 sz
    for d in $(cpu_dirs); do
        c=${d##*/cpu}
        first=$(cut -d, -f1 < "$d/topology/thread_siblings_list" 2>/dev/null) || continue
        [ "$c" = "$first" ] || continue
        l3=$(cat "$d/cache/index3/id" 2>/dev/null) || l3=0
        sz=$(cat "$d/cache/index3/size" 2>/dev/null) || sz=0K
        echo "$l3 $c ${sz%K}"
    done | sort -n -k1,1 -k2,2
}

sib() { cut -d, -f2 -s < "$SYSROOT/devices/system/cpu/cpu$1/topology/thread_siblings_list" 2>/dev/null; }

# Build the ordered list of guest primary cores and the spare (helper) threads.
# Sets globals: GUEST_CORES[], SPARE[], SMT, VENDOR, LAYOUT (description).
detect_layout() {
    VENDOR=$(awk -F': ' '/vendor_id/{print $2; exit}' "$SYSROOT/../proc/cpuinfo" 2>/dev/null)
    [ -n "$VENDOR" ] || VENDOR=$(awk -F': ' '/vendor_id/{print $2; exit}' /proc/cpuinfo 2>/dev/null)
    local nthreads nprim
    nthreads=$(cpu_dirs | wc -l)
    nprim=$(primaries | wc -l)
    SMT=$([ "$nthreads" -gt "$nprim" ] && echo 2 || echo 1)

    # Intel hybrid: P-cores for the guest, E-cores are the spares.
    if [ -d "$SYSROOT/devices/cpu_core" ] && [ -d "$SYSROOT/devices/cpu_atom" ]; then
        local expand; expand() { tr ',' '\n' < "$1" | while read -r r; do
            case $r in *-*) seq "${r%-*}" "${r#*-}";; *) echo "$r";; esac; done; }
        mapfile -t _p < <(expand "$SYSROOT/devices/cpu_core/cpus")
        mapfile -t GUEST_CORES < <(for c in "${_p[@]}"; do
            [ "$c" = "$(cut -d, -f1 < "$SYSROOT/devices/system/cpu/cpu$c/topology/thread_siblings_list" 2>/dev/null)" ] && echo "$c"; done)
        mapfile -t SPARE < <(expand "$SYSROOT/devices/cpu_atom/cpus")
        LAYOUT="Intel hybrid: P-cores ${GUEST_CORES[*]} (guest), E-cores ${SPARE[*]} (helpers), SMT $SMT"
        return
    fi

    # Pick the cache domain with the most L3 (3D V-Cache wins; ties -> lowest id).
    local best
    if [ -n "$RP_CORE_BASE" ]; then
        best=$(primaries | awk -v c="$RP_CORE_BASE" '$2==c{print $1; exit}')
    fi
    [ -n "${best:-}" ] || best=$(primaries | sort -k3,3nr -k1,1n | head -1 | awk '{print $1}')
    mapfile -t GUEST_CORES < <(primaries | awk -v g="$best" '$1==g{print $2}')
    mapfile -t SPARE       < <(primaries | awk -v g="$best" '$1!=g{print $2}')
    local ngroups; ngroups=$(primaries | awk '{print $1}' | sort -u | wc -l)
    LAYOUT="$nprim cores / $nthreads threads, $ngroups L3 domain(s), SMT $SMT; guest domain cores ${GUEST_CORES[*]}"
}

# Given a vCPU count, print the plan: one "vcpu<i> -> host<cpu>" line per vCPU,
# then "emulator -> host<cpu>". Pure function of the detected layout.
plan() {
    local nvcpu="$1" ncores k core s helpers=() i=0
    detect_layout
    ncores=$(( (nvcpu + SMT - 1) / SMT ))
    if [ "${#GUEST_CORES[@]}" -lt "$ncores" ]; then
        log "WARNING: need $ncores cores for $nvcpu vCPUs but the domain has ${#GUEST_CORES[@]}; vCPUs will share cores"
    fi
    echo "# layout: $LAYOUT"
    echo "# vendor: ${VENDOR:-unknown}; vCPUs: $nvcpu; cores needed: $ncores"
    for ((k=0; k<nvcpu; k++)); do
        core=${GUEST_CORES[$(( (k / SMT) % ${#GUEST_CORES[@]} ))]}
        if [ "$SMT" = 2 ] && [ $(( k % 2 )) = 1 ]; then
            s=$(sib "$core"); echo "vcpu$k -> host${s:-$core}"
        else
            echo "vcpu$k -> host$core"
        fi
    done
    # Helper cores (emulator, iothread): prefer domain cores the guest did NOT
    # take, then spares (E-cores / another domain), else overlap the last guest
    # core. Placement only; never exclusive.
    local free_in_domain=("${GUEST_CORES[@]:ncores}")
    if   [ "${#free_in_domain[@]}" -ge 1 ]; then helpers=("${free_in_domain[@]}")
    elif [ "${#SPARE[@]}" -ge 1 ];          then helpers=("${SPARE[@]}")
    else helpers=("${GUEST_CORES[@]: -1}"); fi
    echo "emulator -> host${helpers[0]}"
    [ "${#helpers[@]}" -ge 2 ] && echo "iothread -> host${helpers[1]}" || echo "iothread -> host${helpers[0]}"
}

# --- apply (host side; needs a running VM) ------------------------------------
vcpu_tids() {   # vCPU thread ids in vCPU (cpu-index) order, read straight from /proc.
    # QEMU names each vCPU thread "CPU <n>/KVM"; reading /proc avoids `qm monitor` (deprecated
    # HMP `info cpus`), whose `qm>` prompt otherwise leaks into the qm-start hook output.
    local pid="$1" tid comm idx
    [ -d "/proc/$pid/task" ] || return 0
    for tid in /proc/"$pid"/task/*; do
        tid=${tid##*/}
        comm=$(cat "/proc/$pid/task/$tid/comm" 2>/dev/null) || continue
        case "$comm" in
            "CPU "*"/KVM")
                idx=${comm#CPU }; idx=${idx%/KVM}
                printf '%s %s\n' "$idx" "$tid"
                ;;
        esac
    done | sort -n -k1,1 | awk '{print $2}'
}

apply() {
    local vmid="$1" pid ppath tids=() plan_lines hostcpu tid k=0 governed=0
    command -v qm >/dev/null 2>&1 || { log "qm not found; not on a Proxmox host?"; return 0; }
    ppath="/run/qemu-server/$vmid.pid"
    [ -r "$ppath" ] && pid=$(cat "$ppath") || { log "vm $vmid: no pid file yet; skipping"; return 0; }
    mapfile -t tids < <(vcpu_tids "$pid")
    [ "${#tids[@]}" -ge 1 ] || { log "vm $vmid: could not read vCPU thread ids; skipping"; return 0; }

    mapfile -t plan_lines < <(plan "${#tids[@]}")
    for line in "${plan_lines[@]}"; do log "vm $vmid: $line"; done

    # Pin each vCPU thread to its planned host cpu.
    for line in "${plan_lines[@]}"; do
        case "$line" in
            vcpu*)
                hostcpu=${line##*host}
                tid=${tids[$k]}; k=$((k+1))
                [ -n "$tid" ] && taskset -pc "$hostcpu" "$tid" >/dev/null 2>&1 \
                    || log "vm $vmid: taskset vcpu$((k-1)) tid=$tid -> $hostcpu failed"
                ;;
        esac
    done

    # Move the helper (non-vCPU) threads of this QEMU process off the vCPUs.
    if [ "$RP_PIN_HELPERS" = 1 ]; then
        local emu io t
        emu=$(printf '%s\n' "${plan_lines[@]}" | sed -n 's/^emulator -> host//p')
        io=$(printf '%s\n' "${plan_lines[@]}" | sed -n 's/^iothread -> host//p')
        for t in /proc/"$pid"/task/*; do
            t=${t##*/}
            printf '%s\n' "${tids[@]}" | grep -qx "$t" && continue   # a vCPU thread
            taskset -pc "${emu:-0}" "$t" >/dev/null 2>&1 || true
        done
        [ -n "$io" ] && log "vm $vmid: helper threads -> host$emu (io domain host$io)"
    fi

    # Host governor: performance. Host-wide, so it helps every guest, not just this one.
    if [ "$RP_SET_GOVERNOR" = 1 ]; then
        local g
        for g in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_governor; do
            [ -w "$g" ] && { echo performance > "$g" 2>/dev/null && governed=1; }
        done
        [ "$governed" = 1 ] && log "vm $vmid: host governor set to performance"
    fi
    log "vm $vmid: pinning applied (${#tids[@]} vCPUs)"
}

# --- entry --------------------------------------------------------------------
main() {
    if [ "${1:-}" = "--plan" ]; then
        shift
        local nvcpu="${1:?usage: realpc-pin.sh --plan <nvcpu> [--sysroot DIR]}"; shift || true
        [ "${1:-}" = "--sysroot" ] && { SYSROOT="$2"; shift 2; }
        plan "$nvcpu"
        return 0
    fi
    local vmid="${1:?hookscript: missing vmid}" phase="${2:-}"
    [ "$phase" = "post-start" ] || exit 0   # only act once the vCPUs exist
    exec >>"$RP_LOG" 2>&1
    log "vm $vmid: post-start"
    apply "$vmid"
}

main "$@"
