#!/usr/bin/env python3
"""Open reimplementation of the anti-detection changes in the closed "Strong" kvm.ko.

The author ships a modified kvm.ko only as a binary (no source). Its published strings
describe what it does:
    emulate_hypercall ... return UD_VECTOR
    fix_hypercall     ... return UD_VECTOR
This script re-implements those behaviors in the kernel's own KVM source, so you can build
the module yourself and never load the author's unverifiable binary.

PER-VM GATING (realpc-cloak): kvm.ko is loaded host-wide, but every anti-detection behavior
here is applied ONLY to a VM that opted in. The opt-in is a dedicated marker CPUID leaf
(function 0x4F4C5043, eax 0x52504331 = "RPC1") that our patched QEMU adds when the per-VM
property `realpc-cloak=on` is set (configvm's CFG_CLOAK). kvm.ko records that VM in a small
registry, strips the marker so the guest never sees it, and then applies: native KVM
hypercall -> #UD, KVM paravirt MSRs -> #GP (guest only), and clears the hypervisor CPUID bit
and KVM signature/feature leaves. A VM WITHOUT the marker (normal guests, macOS) is left on
stock KVM. This is NOT a general flag like hypervisor=off: only our QEMU sets the marker.

usage: kvm-antidetect.py path/to/arch/x86/kvm/x86.c
Edits x86.c and the sibling cpuid.c in place. Idempotent (refuses if already patched).
"""
import re
import sys
from pathlib import Path

MARKER_FUNCTION = "0x4F4C5043"
MARKER_EAX = "0x52504331"

path = sys.argv[1]
src = open(path).read()
original_src = src
cpuid_path = Path(path).with_name("cpuid.c")
cpuid = cpuid_path.read_text()
original_cpuid = cpuid

already_patched = "realpc anti-detection" in src


def find_body_open_brace(text, signature):
    """Return the index of the opening brace of the DEFINITION of `signature`.

    Skips a forward declaration (`signature;`): only the definition is followed by `{`.
    """
    pos = 0
    while True:
        i = text.index(signature, pos)
        after = text[i + len(signature):]
        m = re.match(r"\s*", after)
        if after[m.end():m.end() + 1] == "{":
            return text.index("{", i)
        pos = i + len(signature)


def insert_at_body_start(text, signature, code, label):
    """Insert `code` immediately after the opening brace of `signature`'s definition."""
    brace = find_body_open_brace(text, signature)
    print(f"gated {label}")
    return text[:brace + 1] + "\n" + code + text[brace + 1:]


# The per-VM cloak registry and its helpers live in x86.c (non-static), so cpuid.c can call
# them via an extern declaration; kvm.ko links both translation units into one module.
REGISTRY = """
/* realpc anti-detection: per-VM cloak registry. A VM is cloaked only when its QEMU added the
 * realpc-cloak marker CPUID leaf (see cpuid.c). Every anti-detection behavior is gated on
 * this, so guests that did not opt in (normal VMs, macOS) run on stock KVM. */
static DEFINE_SPINLOCK(realpc_cloak_lock);
static struct kvm *realpc_cloak_vms[64];

bool realpc_is_cloaked(struct kvm *kvm)
{
\tint i;
\tbool found = false;
\tunsigned long flags;

\tspin_lock_irqsave(&realpc_cloak_lock, flags);
\tfor (i = 0; i < 64; i++)
\t\tif (realpc_cloak_vms[i] == kvm) {
\t\t\tfound = true;
\t\t\tbreak;
\t\t}
\tspin_unlock_irqrestore(&realpc_cloak_lock, flags);
\treturn found;
}

void realpc_set_cloaked(struct kvm *kvm)
{
\tint i, slot = -1;
\tunsigned long flags;

\tspin_lock_irqsave(&realpc_cloak_lock, flags);
\tfor (i = 0; i < 64; i++) {
\t\tif (realpc_cloak_vms[i] == kvm) {
\t\t\tslot = -2;
\t\t\tbreak;
\t\t}
\t\tif (!realpc_cloak_vms[i] && slot < 0)
\t\t\tslot = i;
\t}
\tif (slot >= 0) {
\t\trealpc_cloak_vms[slot] = kvm;
\t\t/* realpc T2: for this cloaked VM, disable KVM's FIX_HYPERCALL_INSN quirk so a
\t\t * wrong-vendor hypercall insn (VMMCALL on Intel / VMCALL on AMD) takes a real
\t\t * hardware #UD instead of KVM rewriting the instruction bytes -- no emulator
\t\t * patch path, no CR2 side effect. Per-VM: only VMs recorded here are affected;
\t\t * every other guest keeps stock KVM quirk behaviour. Equivalent to userspace
\t\t * KVM_CAP_DISABLE_QUIRKS2 but scoped to the cloak registry we already own. */
\t\tkvm->arch.disabled_quirks |= KVM_X86_QUIRK_FIX_HYPERCALL_INSN;
\t}
\tspin_unlock_irqrestore(&realpc_cloak_lock, flags);
}

void realpc_clear_cloaked(struct kvm *kvm)
{
\tint i;
\tunsigned long flags;

\tspin_lock_irqsave(&realpc_cloak_lock, flags);
\tfor (i = 0; i < 64; i++)
\t\tif (realpc_cloak_vms[i] == kvm)
\t\t\trealpc_cloak_vms[i] = NULL;
\tspin_unlock_irqrestore(&realpc_cloak_lock, flags);
}

"""

if already_patched:
    print("already patched:", path)
else:
    # Registry helpers, placed on the line where the first patched function is defined.
    _sig = "int kvm_emulate_hypercall(struct kvm_vcpu *vcpu)"
    _def_brace = find_body_open_brace(src, _sig)
    _def_sig = src.rindex(_sig, 0, _def_brace)       # the definition (skip any forward decl)
    _def_start = src.rfind("\n", 0, _def_sig) + 1    # 0 when the definition starts the file
    src = src[:_def_start] + REGISTRY + src[_def_start:]

    # 1. kvm_emulate_hypercall: for a cloaked VM with no Xen/Hyper-V hypercall, the native KVM
    #    hypercall raises #UD (bare metal). Non-cloaked VMs keep the stock native hypercall.
    src = insert_at_body_start(
        src,
        "int kvm_emulate_hypercall(struct kvm_vcpu *vcpu)",
        """\t/* realpc anti-detection: no native KVM hypercall for a cloaked guest (bare-metal look);
\t * Xen/Hyper-V paths are left to the stock code below. */
\tif (realpc_is_cloaked(vcpu->kvm) &&
\t    !kvm_xen_hypercall_enabled(vcpu->kvm) &&
\t    !kvm_hv_hypercall_enabled(vcpu)) {
\t\tkvm_queue_exception(vcpu, UD_VECTOR);
\t\treturn 1;
\t}
""",
        "kvm_emulate_hypercall",
    )

    # 2. emulator_fix_hypercall: a cloaked guest gets #UD instead of the VMCALL<->VMMCALL patch.
    src = insert_at_body_start(
        src,
        "static int emulator_fix_hypercall(struct x86_emulate_ctxt *ctxt)",
        """\t/* realpc anti-detection: synthesize #UD for a cloaked guest, never patch the insn. */
\tif (realpc_is_cloaked(emul_to_vcpu(ctxt)->kvm)) {
\t\tctxt->exception.error_code_valid = false;
\t\tctxt->exception.vector = UD_VECTOR;
\t\tctxt->have_exception = true;
\t\treturn X86EMUL_PROPAGATE_FAULT;
\t}
""",
        "emulator_fix_hypercall",
    )

    # 3. kvm_arch_destroy_vm: drop the VM from the cloak registry so a reused struct kvm pointer
    #    cannot be mistaken for a cloaked VM.
    src = insert_at_body_start(
        src,
        "void kvm_arch_destroy_vm(struct kvm *kvm)",
        "\trealpc_clear_cloaked(kvm);\n",
        "kvm_arch_destroy_vm",
    )

    # 4. A verifiable marker in the module metadata:  modinfo kvm | grep realpc
    if "MODULE_INFO(realpc" not in src:
        src = src.rstrip() + '\n\nMODULE_INFO(realpc, "antidetect");\n'


# 5. Make the architectural KVM MSRs unavailable to a CLOAKED guest. Returning 1 injects #GP.
# Host-initiated reads (QEMU state save/restore) are always served. Linux 7.0 renamed the old
# static kvm_get_msr handler to kvm_get_msr_common; accept only these two exact definitions.
if "realpc_kvm_msr_gp" not in src:
    signatures = (
        "int kvm_get_msr_common(struct kvm_vcpu *vcpu, struct msr_data *msr_info)",
        "static int kvm_get_msr(struct kvm_vcpu *vcpu, struct msr_data *msr_info)",
    )
    function_pos = -1
    for signature in signatures:
        function_pos = src.find(signature)
        if function_pos >= 0:
            break
    if function_pos < 0:
        raise SystemExit("Cannot find kvm_get_msr_common or legacy kvm_get_msr")
    brace = src.find("{", function_pos + len(signature))
    if brace < 0:
        raise SystemExit("Cannot find KVM MSR handler body")
    patch = """
\t/* realpc_kvm_msr_gp: a cloaked GUEST's RDMSR of KVM MSRs raises #GP (bare metal has no such
\t * MSRs). The whole architectural KVM MSR range 0x4b564d00-0x4b564dff is gated, not just the
\t * currently-defined MSRs: detectors probe the entire ASCII-tag range, and a hole (some index
\t * served, some #GP) is itself a tell. Unknown MSRs OUTSIDE this range keep KVM's stock
\t * behaviour (suppressing #GP for them would be a detect of its own). Host-initiated reads from
\t * QEMU (KVM_GET_MSRS for state save/restore) are always served, or QEMU aborts on
\t * start/migration with a kvm_get_msrs assertion. */
\tif (realpc_is_cloaked(vcpu->kvm) &&
\t    !msr_info->host_initiated &&
\t    msr_info->index >= 0x4b564d00 &&
\t    msr_info->index <= 0x4b564dff)
\t\treturn 1;
"""
    src = src[:brace + 1] + patch + src[brace + 1:]

# Forward prototypes for the registry helpers. The helpers are defined once (in REGISTRY, next to
# kvm_emulate_hypercall late in x86.c) but referenced earlier -- the KVM MSR handler that gets the
# #GP gate sits well above that definition. Place the prototypes before the earliest function that
# references them, so every use is preceded by a declaration and every definition by a prototype.
# This fixes -Wimplicit-function-declaration and -Werror=missing-prototypes regardless of the order
# these functions happen to appear in this kernel's x86.c.
if "realpc_cloak_prototypes" not in src:
    protos = (
        "/* realpc_cloak_prototypes */\n"
        "bool realpc_is_cloaked(struct kvm *kvm);\n"
        "void realpc_set_cloaked(struct kvm *kvm);\n"
        "void realpc_clear_cloaked(struct kvm *kvm);\n\n"
    )
    ref_signatures = (
        "int kvm_get_msr_common(struct kvm_vcpu *vcpu, struct msr_data *msr_info)",
        "static int kvm_get_msr(struct kvm_vcpu *vcpu, struct msr_data *msr_info)",
        "static int emulator_fix_hypercall(struct x86_emulate_ctxt *ctxt)",
        "int kvm_emulate_hypercall(struct kvm_vcpu *vcpu)",
        "void kvm_arch_destroy_vm(struct kvm *kvm)",
    )
    ref_positions = [p for p in (src.find(s) for s in ref_signatures) if p >= 0]
    if not ref_positions:
        raise SystemExit("Cannot place realpc cloak prototypes: no reference function found")
    earliest = min(ref_positions)
    proto_at = src.rfind("\n", 0, earliest) + 1
    src = src[:proto_at] + protos + src[proto_at:]

# 7. realpc T3 (DR6.B0 on single-step). On bare-metal Intel, a TF single-step whose resulting RIP
# also matches an ENABLED guest code breakpoint delivers ONE #DB with both DR6.BS (single-step
# done) and the matching DR6.Bn (code breakpoint) set. Stock KVM's kvm_vcpu_do_singlestep queues
# the #DB with DR6_BS only, so a guest that arms DR0 on the instruction right after an emulated
# CPUID sees BS without B0 -- the vmaware VM::TRAP "hypervisor interception" tell (measured guest
# DR6 0xffff4ff0 vs bare-metal 0xffff4ff1). For a CLOAKED guest only, recompute the code-breakpoint
# bits at the current RIP -- exactly as kvm_vcpu_check_code_breakpoint already does for the guest's
# own dr7 (same kvm_vcpu_check_hw_bp / DR7_BP_EN_MASK / kvm_is_code_breakpoint_inhibited helpers,
# all in scope here) -- and OR them into the single-step payload. Non-cloaked guests keep the stock
# DR6_BS-only behaviour. The anchor queues DR6_BS literally and is unique: the breakpoint-match
# site in kvm_vcpu_check_code_breakpoint queues a computed `dr6`, not DR6_BS.
if "realpc_singlestep_bp" not in src:
    anchor = "\tkvm_queue_exception_p(vcpu, DB_VECTOR, DR6_BS);"
    occurrences = src.count(anchor)
    if occurrences != 1:
        raise SystemExit(
            "realpc T3: expected exactly one single-step DR6_BS queue site in "
            "kvm_vcpu_do_singlestep, found %d" % occurrences)
    # kvm_is_code_breakpoint_inhibited is static and, in some kernels (e.g. pve 7.0.14), is defined
    # AFTER kvm_vcpu_do_singlestep, so a bare call hits -Werror=implicit-function-declaration. Emit a
    # file-scope forward prototype right before the do_singlestep definition. Declaring a static
    # function ahead of its definition is legal and order-independent: a redundant prototype (kernels
    # that define it earlier) is harmless and cannot conflict. kvm_vcpu_check_hw_bp is left alone --
    # it already resolves before this call site. (The prototype text below is matched verbatim
    # against this kernel's own definition.)
    ss_sig = "static int kvm_vcpu_do_singlestep(struct kvm_vcpu *vcpu)"
    if ss_sig not in src:
        raise SystemExit("realpc T3: cannot find kvm_vcpu_do_singlestep definition")
    ss_brace = find_body_open_brace(src, ss_sig)
    ss_def = src.rindex(ss_sig, 0, ss_brace)
    ss_line = src.rfind("\n", 0, ss_def) + 1
    proto = (
        "/* realpc anti-detection (realpc_singlestep_bp): forward prototype so the T3 patch inside\n"
        " * kvm_vcpu_do_singlestep can call this static helper regardless of where the kernel defines\n"
        " * it (pve 7.0.14 defines it below this function). */\n"
        "static bool kvm_is_code_breakpoint_inhibited(struct kvm_vcpu *vcpu);\n"
    )
    src = src[:ss_line] + proto + src[ss_line:]
    replacement = (
        "\t/* realpc anti-detection (realpc_singlestep_bp, T3): fold any enabled guest code\n"
        "\t * breakpoint at the resulting RIP into the single-step DR6 so BS and Bn arrive together,\n"
        "\t * matching bare-metal #DB accounting. Cloaked guests only; mirrors the guest-dr7 path of\n"
        "\t * kvm_vcpu_check_code_breakpoint. */\n"
        "\t{\n"
        "\t\tunsigned long realpc_db6 = DR6_BS;\n"
        "\n"
        "\t\tif (realpc_is_cloaked(vcpu->kvm) &&\n"
        "\t\t    (vcpu->arch.dr7 & DR7_BP_EN_MASK) &&\n"
        "\t\t    !kvm_is_code_breakpoint_inhibited(vcpu))\n"
        "\t\t\trealpc_db6 |= kvm_vcpu_check_hw_bp(kvm_get_linear_rip(vcpu), 0,\n"
        "\t\t\t\t\t\t\t  vcpu->arch.dr7, vcpu->arch.db);\n"
        "\n"
        "\t\tkvm_queue_exception_p(vcpu, DB_VECTOR, realpc_db6);\n"
        "\t}"
    )
    src = src.replace(anchor, replacement, 1)
    print("gated kvm_vcpu_do_singlestep (realpc_singlestep_bp)")

# 6. In cpuid.c: detect the QEMU realpc-cloak marker, record the VM, strip the marker, and for a
# cloaked VM clear the hypervisor bit and the KVM signature/feature leaves. Non-cloaked VMs are
# untouched. This runs when userspace installs the vCPU CPUID, not in the timing path.
if "realpc_cloak_marker" not in cpuid:
    signature = "void kvm_vcpu_after_set_cpuid(struct kvm_vcpu *vcpu)"
    function_pos = cpuid.find(signature)
    if function_pos < 0:
        raise SystemExit("Cannot find kvm_vcpu_after_set_cpuid")
    # Insert after the function's local declarations, before the first state-setup statement.
    # The exact statement there differs by kernel: 7.0.x zeroes the per-vCPU cpu_caps array;
    # 6.5 has no cpu_caps and instead assigns guest_supported_xcr0. Try each -- both sit right
    # after the declarations, so inserting before them keeps declarations-before-statements.
    anchor = next((c for c in (
        "\tmemset(vcpu->arch.cpu_caps, 0, sizeof(vcpu->arch.cpu_caps));",
        "\tvcpu->arch.guest_supported_xcr0 =",
    ) if cpuid.find(c, function_pos) >= 0), None)
    if anchor is None:
        raise SystemExit("Cannot find kvm_vcpu_after_set_cpuid initialization anchor")
    anchor_pos = cpuid.find(anchor, function_pos)
    patch = (
        # Own scope with our own locals: 6.5's kvm_vcpu_after_set_cpuid declares only `best`,
        # while 7.0.x also has `i`/`entry`. Declaring them here compiles on both (a harmless
        # shadow on 7.0.x; KVM is not built with -Wshadow).
        "\t{\n"
        "\tint i;\n"
        "\tstruct kvm_cpuid_entry2 *entry, *best;\n"
        "\t/* realpc_cloak_marker: QEMU adds CPUID leaf " + MARKER_FUNCTION + " (eax " + MARKER_EAX
        + ") only when\n"
        "\t * the per-VM realpc-cloak property is set. Record the VM, then strip the marker so the\n"
        "\t * guest never sees it. */\n"
        "\textern void realpc_set_cloaked(struct kvm *kvm);\n"
        "\textern bool realpc_is_cloaked(struct kvm *kvm);\n"
        "\tfor (i = 0; i < vcpu->arch.cpuid_nent; i++) {\n"
        "\t\tentry = &vcpu->arch.cpuid_entries[i];\n"
        "\t\tif (entry->function == " + MARKER_FUNCTION + " && entry->eax == " + MARKER_EAX + ") {\n"
        "\t\t\trealpc_set_cloaked(vcpu->kvm);\n"
        "\t\t\t/* Remove the marker entry entirely -- shift the tail down and shrink nent --\n"
        "\t\t\t * so cpuid_entries stays well-formed and sorted. Zeroing it instead left a\n"
        "\t\t\t * stray function=0 duplicate that corrupted CPUID emulation and reset the\n"
        "\t\t\t * guest at the UEFI boot loader (bootmgfw.efi): the cloak bootloop. */\n"
        "\t\t\tmemmove(entry, entry + 1,\n"
        "\t\t\t        (vcpu->arch.cpuid_nent - i - 1) * sizeof(*entry));\n"
        "\t\t\tvcpu->arch.cpuid_nent--;\n"
        "\t\t\ti--;\n"
        "\t\t\tcontinue;\n"
        "\t\t}\n"
        "\t}\n"
        "\n"
        "\tif (realpc_is_cloaked(vcpu->kvm)) {\n"
        "\t\t/* CPUID.1:ECX[31] is clear on bare metal. */\n"
        "\t\tbest = kvm_find_cpuid_entry(vcpu, 1);\n"
        "\t\tif (best)\n"
        "\t\t\tbest->ecx &= ~BIT(31);\n"
        "\n"
        "\t\t/* no KVM signature or PV feature bits. */\n"
        "\t\tfor (i = 0; i < vcpu->arch.cpuid_nent; i++) {\n"
        "\t\t\tentry = &vcpu->arch.cpuid_entries[i];\n"
        "\t\t\tif (entry->function == KVM_CPUID_SIGNATURE ||\n"
        "\t\t\t    entry->function == KVM_CPUID_FEATURES) {\n"
        "\t\t\t\t/* Remove, don't zero: a zeroed entry becomes a stray function=0\n"
        "\t\t\t\t * duplicate that corrupts CPUID emulation (same bootloop class). */\n"
        "\t\t\t\tmemmove(entry, entry + 1,\n"
        "\t\t\t\t        (vcpu->arch.cpuid_nent - i - 1) * sizeof(*entry));\n"
        "\t\t\t\tvcpu->arch.cpuid_nent--;\n"
        "\t\t\t\ti--;\n"
        "\t\t\t}\n"
        "\t\t}\n"
        "\t}\n"
        "\t}\n"
        "\n"
    )
    cpuid = cpuid[:anchor_pos] + patch + cpuid[anchor_pos:]

# Validate and prepare both files before writing either one. A missing anchor must not leave a
# half-patched kernel tree that a later retry could mistake for a complete injection.
if src != original_src:
    open(path, "w").write(src)
    print("done:", path)
if cpuid != original_cpuid:
    cpuid_path.write_text(cpuid)
    print("done:", cpuid_path)
