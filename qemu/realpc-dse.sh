#!/bin/bash
# realpc-dse.sh - add the per-VM DSE (Driver Signature Enforcement) opt-in to QEMU.
#
# Adds a `-cpu ...,realpc-dse=on` property (off by default). When a VM sets it, QEMU adds a
# second marker CPUID leaf (function 0x4F4C5044, eax 0x52504332 = "RPC2"), distinct from the
# realpc-cloak marker. The patched kvm.ko detects it, records the VM, strips the marker (the
# guest never sees it), and for that VM alone locates CI!g_CiOptions and writes 0 (real DSE
# off, write-zero mechanism). No other VM is affected. configvm sets this via CFG_DSE.
#
# MUST run AFTER realpc-cloak.sh: it anchors on the X86CPU field and -cpu property that
# realpc-cloak.sh adds, so the two markers sit adjacent and the packaging diff stays ordered.
# Every edit is verified: a missing anchor stops the build.
#
# Version: 1.0.0
set -euo pipefail

S() {
  local expr=$1 f=$2 before
  [ -f "$f" ] || { echo "realpc-dse.sh ERROR: missing $f" >&2; exit 1; }
  before=$(md5sum < "$f")
  sed -i "$expr" "$f"
  [ "$before" != "$(md5sum < "$f")" ] || { echo "realpc-dse.sh ERROR: no match in $f: $expr" >&2; exit 1; }
}

# 1. Boolean field on X86CPU, right after the realpc_cloak field that realpc-cloak.sh added.
S 's/    bool realpc_cloak;/    bool realpc_cloak;\n    bool realpc_dse;/' target/i386/cpu.h

# 2. The -cpu property, right after the realpc-cloak property.
S 's/    DEFINE_PROP_BOOL("realpc-cloak", X86CPU, realpc_cloak, false),/    DEFINE_PROP_BOOL("realpc-cloak", X86CPU, realpc_cloak, false),\n    DEFINE_PROP_BOOL("realpc-dse", X86CPU, realpc_dse, false),/' target/i386/cpu.c

# 3. Append the DSE marker CPUID entry just before the entry count is finalized (the stock
#    line is still present after realpc-cloak.sh inserted its own block before it).
S 's/    cpuid_data.cpuid.nent = cpuid_i;/    if (cpu->realpc_dse) {\n        c = \&cpuid_data.entries[cpuid_i++];\n        memset(c, 0, sizeof(*c));\n        c->function = 0x4F4C5044;\n        c->eax = 0x52504332;\n    }\n    cpuid_data.cpuid.nent = cpuid_i;/' target/i386/kvm/kvm.c

# Note: like realpc-cloak, the new -cpu property must also be registered in pve-qemu's
# recognized-CPUID-flags-x86_64 list (build.sh handles it, next to realpc-cloak).

echo "realpc-dse.sh: applied"
