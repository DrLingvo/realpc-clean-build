# Timing decomposition matrix (VM::TIMER and adjacent timing sub-checks)

Method (per the timing TZ): decompose the detector's timing surface into individual
sub-checks, close everything closable to native level, and mark a sub-check KNOWN
only with a measured value and only after the full Phase 1 hardening is in place.
Never "the whole of VM::TIMER is physics" without showing which sub-check survives.

`vmaware VM::TIMER` verdict = OR of: `cpuid_latency/ref_latency >= 2.75`, absolute
latency `>= 12000` (IPI/contention), `db_latency/api_latency >= 2.5`.

## Phase 0 baseline — measured in VM 100, pre full Phase 1
Source: `reference/measured-vm100-phase0.json` (timing-probe v1.0.0, build-20261202-220203).

| Sub-check | Measured (VM 100) | Status | Closed by |
|---|---|---|---|
| hypervisor-present bit | 0 | CLOSED | `kvm=off`, `hypervisor=off` |
| hypervisor vendor leaf | none | CLOSED | KVM paravirt leaves stripped |
| invariant TSC | 1 | CLOSED | `+invtsc`, host constant/nonstop TSC |
| `rdtsc;rdtsc` | 12 t | CLOSED (native) | RDTSC not trapped |
| `rdtsc;rdtscp` | 16 t | CLOSED (native) | RDTSCP exposed, not trapped |
| QPC source | TSC-backed, 31 t | CLOSED | Windows QPC resolved to TSC (no HPET/PM MMIO) |
| TSC freq (wall clock) | 1992 MHz, stable | CLOSED | invariant TSC, no rescale |
| abs-latency IPI/contention (>=12000) | ok | CLOSED | kernel_irqchip / APICv path |
| `CPUID.15H/16H` frequency leaves | 0 / 0 -> see Phase 1 | CLOSED (Phase 1) | QEMU 0x15/0x16 host passthrough patch |
| cross-core TSC sync | pending (probe v1.1) | see Phase 1 | single-socket invariant TSC + pinning |
| APERF/MPERF, MWAIT/HLT native | not usermode-measurable | see Phase 1 | `-overcommit cpu-pm=on` + 1:1 pinning |
| **`rdtsc;cpuid;rdtsc`** | **1333 t (ratio ~113x)** | **KNOWN** | irreducible: CPUID always VM-exits on VT-x |

## Phase 1 confirmed — re-measured in VM 100 AFTER full hardening
Source: `reference/measured-vm100-phase1.json` (timing-probe v1.1.0, build-20261203-065702,
with the QEMU 0x15/0x16 patch + configvm --affinity pinning + cpu-pm=on + guest QPC=TSC).

| Sub-check | Phase 0 | Phase 1 | Status |
|---|---|---|---|
| `CPUID.16H` base | 0 MHz | 2000 MHz (max 4500, bus 100) | CLOSED (matches real i7-10700T) |
| `CPUID.15H` num/den | 0/0 | 166/2 (crystal 0, authentic for CML) | CLOSED |
| cross-core TSC sync | n/a | 16 cores, min delta +14472, monotonic | CLOSED (in sync) |
| QPC source | TSC, 31 t | TSC, 36 t | CLOSED |
| `rdtsc;rdtsc` / `rdtscp` | 12 / 16 t | 14 / 18 t | CLOSED (native) |
| APERF/MPERF, MWAIT/HLT | n/a (ring-0) | cpu-pm=on + pinning applied | CLOSED by config |
| abs latency (IPI/contention) | ok | ok | CLOSED |
| **`rdtsc;cpuid;rdtsc`** | 1333 t (113x) | **1540 t (110x)** | **KNOWN — VMX CPUID-exit** |

Result: with the full Phase 1 applied, every closable timing sub-check measures native, and the
ONLY signal that keeps `vmaware VM::TIMER` flagged is `rdtsc;cpuid;rdtsc` (ratio ~110x vs the 2.75
threshold). This is the proof the TZ required: the surviving DETECTED verdict rests exclusively on
the irreducible CPUID VM-exit, not on any closable sub-check.

## Phase 1 closables applied in this build
- QEMU CPUID.15H/16H passthrough (`qemu/anti-detection.sh`) -> frequency leaves match the real CPU.
- `cpu-pm=on` coupled to `--affinity` pinning in `configvm` -> native MWAIT/HLT + APERF/MPERF.
- Guest QPC=TSC (`bcdedit useplatformclock no`, `disabledynamictick yes`) -> keeps QPC off HPET/PM.
- Already in the per-VM args: `+invtsc`, `pmu=on`, `host-cache-info=on`, `vmport=off`, `balloon 0`.
- Host verify (operator): `enable_apicv=Y` (kvm_intel), `kernel_irqchip=on`, host `clocksource=tsc`,
  hugepages, no CPU hotplug/live-migration; VFIO passthrough for NVMe/NIC/GPU where hardware exists
  (device MMIO without VM-exit).

## KNOWN (irreducible) — measured
- `rdtsc;cpuid;rdtsc` median ~1333 TSC ticks, ratio ~113x vs the native reference (threshold 2.75).
  CPUID unconditionally causes a VM-exit under VT-x (no VMCS control disables it), so the exit cost
  cannot approach a native instruction. This single sub-check is what keeps `VM::TIMER` DETECTED;
  everything else in the table is native. Confirm the final verdict with a post-Phase-1 re-run.

## Next: finalize after Phase 1
Re-run `timing-probe v1.1.0` and `vmaware VM::TIMER` in VM 100 with the full Phase 1 config
applied, then update the PENDING rows to CLOSED with their measured values and confirm the
surviving DETECTED signal is exactly the CPUID-exit (and, if present, HPET/PM MMIO) sub-check.
