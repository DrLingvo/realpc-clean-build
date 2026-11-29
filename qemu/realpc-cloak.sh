#!/bin/bash
# realpc-cloak.sh - add the dedicated per-VM anti-detection opt-in to QEMU.
#
# Adds a `-cpu ...,realpc-cloak=on` property (off by default). When a VM sets it, QEMU adds a
# marker CPUID leaf (function 0x4F4C5043, eax 0x52504331). The patched kvm.ko detects that
# marker, records the VM as cloaked, strips the marker (the guest never sees it), and applies
# anti-detection to that VM alone. No other VM is affected. configvm sets this via CFG_CLOAK.
#
# Anchored on stock QEMU lines so it applies whether or not host-sensors.patch ran. Every edit
# is verified: a missing anchor stops the build.
#
# Version: 1.1.0
set -euo pipefail

S() {
  local expr=$1 f=$2 before
  [ -f "$f" ] || { echo "realpc-cloak.sh ERROR: missing $f" >&2; exit 1; }
  before=$(md5sum < "$f")
  sed -i "$expr" "$f"
  [ "$before" != "$(md5sum < "$f")" ] || { echo "realpc-cloak.sh ERROR: no match in $f: $expr" >&2; exit 1; }
}

# 1. Boolean field on X86CPU (after the stock kvm_pv_enforce_cpuid field).
S 's/    bool kvm_pv_enforce_cpuid;/    bool kvm_pv_enforce_cpuid;\n    bool realpc_cloak;/' target/i386/cpu.h

# 2. The -cpu property (after the stock lmce property).
S 's/    DEFINE_PROP_BOOL("lmce", X86CPU, enable_lmce, false),/    DEFINE_PROP_BOOL("lmce", X86CPU, enable_lmce, false),\n    DEFINE_PROP_BOOL("realpc-cloak", X86CPU, realpc_cloak, false),/' target/i386/cpu.c

# 3. Append the marker CPUID entry just before the entry count is finalized.
S 's/    cpuid_data.cpuid.nent = cpuid_i;/    if (cpu->realpc_cloak) {\n        c = \&cpuid_data.entries[cpuid_i++];\n        memset(c, 0, sizeof(*c));\n        c->function = 0x4F4C5043;\n        c->eax = 0x52504331;\n    }\n    cpuid_data.cpuid.nent = cpuid_i;/' target/i386/kvm/kvm.c

# 4. pve-qemu's packaging (debian/rules "install") dumps the built qemu-system-x86_64's recognized
#    CPU flags with parse-cpu-flags.pl and `diff -u`s them against a committed expected list. Our
#    new -cpu property shows up in that dump, so without this the diff aborts the build. Add it to
#    the expected file in the same sorted position the parser emits it: immediately after rdtscp.
S 's/^rdtscp$/rdtscp\nrealpc-cloak/' debian/recognized-CPUID-flags-x86_64

echo "realpc-cloak.sh: applied"
