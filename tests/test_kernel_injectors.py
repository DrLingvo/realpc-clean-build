#!/usr/bin/env python3
"""Fixture tests for the source-to-source KVM patchers (no kernel build required)."""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ANTIDETECT = ROOT / "kernel" / "kvm-antidetect.py"
JITTER = ROOT / "kernel" / "kvm-cpuid-jitter.py"

X86_FIXTURE = r'''
int kvm_emulate_hypercall(struct kvm_vcpu *vcpu);
static int emulator_fix_hypercall(struct x86_emulate_ctxt *ctxt);

int kvm_emulate_hypercall(struct kvm_vcpu *vcpu)
{
	if (kvm_xen_hypercall_enabled(vcpu->kvm))
		return kvm_xen_hypercall(vcpu);
	if (kvm_hv_hypercall_enabled(vcpu))
		return kvm_hv_hypercall(vcpu);
	return 0;
}

static int emulator_fix_hypercall(struct x86_emulate_ctxt *ctxt)
{
	if (ctxt->have_exception) {
		return X86EMUL_PROPAGATE_FAULT;
	}
	return X86EMUL_CONTINUE;
}

void kvm_arch_destroy_vm(struct kvm *kvm)
{
	kvm_free_vcpus(kvm);
}

int kvm_get_msr_common(struct kvm_vcpu *vcpu, struct msr_data *msr_info)
{
	switch (msr_info->index) {
	default:
		return 1;
	}
}

static int kvm_vcpu_do_singlestep(struct kvm_vcpu *vcpu)
{
	struct kvm_run *kvm_run = vcpu->run;

	if (vcpu->guest_debug & KVM_GUESTDBG_SINGLESTEP) {
		kvm_run->debug.arch.dr6 = DR6_BS | DR6_ACTIVE_LOW;
		kvm_run->debug.arch.pc = kvm_get_linear_rip(vcpu);
		kvm_run->debug.arch.exception = DB_VECTOR;
		kvm_run->exit_reason = KVM_EXIT_DEBUG;
		return 0;
	}
	kvm_queue_exception_p(vcpu, DB_VECTOR, DR6_BS);
	return 1;
}
'''

CPUID_FIXTURE = r'''
int kvm_emulate_cpuid(struct kvm_vcpu *vcpu)
{
	int rv = 0;
	if (vcpu == 0) {
		return 1;
	}
	return rv;
}
'''

CPUID_AFTER_SET_FIXTURE = r'''
void kvm_vcpu_after_set_cpuid(struct kvm_vcpu *vcpu)
{
	struct kvm_lapic *apic = vcpu->arch.apic;
	struct kvm_cpuid_entry2 *best;
	struct kvm_cpuid_entry2 *entry;
	bool allow_gbpages;
	int i;

	memset(vcpu->arch.cpu_caps, 0, sizeof(vcpu->arch.cpu_caps));
	kvm_update_cpuid_runtime(vcpu);
}
'''


# Kernel 6.5 layout: kvm_vcpu_after_set_cpuid is `static void`, has no per-vCPU cpu_caps array,
# and declares only `best` (no i/entry). The injector must anchor on guest_supported_xcr0 and
# bring its own loop locals in a nested scope.
CPUID_AFTER_SET_FIXTURE_65 = r'''
static void kvm_vcpu_after_set_cpuid(struct kvm_vcpu *vcpu)
{
	struct kvm_lapic *apic = vcpu->arch.apic;
	struct kvm_cpuid_entry2 *best;

	best = kvm_find_cpuid_entry(vcpu, 1);
	if (best && apic)
		kvm_apic_set_version(vcpu);

	vcpu->arch.guest_supported_xcr0 =
		cpuid_get_supported_xcr0(vcpu->arch.cpuid_entries, vcpu->arch.cpuid_nent);
	kvm_update_pv_runtime(vcpu);
}
'''


class InjectorTest(unittest.TestCase):
    def run_patch(self, script, source, cpuid_source=CPUID_AFTER_SET_FIXTURE):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "source.c"
            path.write_text(source, encoding="utf-8")
            if script == ANTIDETECT:
                path.with_name("cpuid.c").write_text(cpuid_source, encoding="utf-8")
            proc = subprocess.run(
                [sys.executable, str(script), str(path)],
                text=True, capture_output=True, check=False,
            )
            cpuid_path = path.with_name("cpuid.c")
            cpuid = cpuid_path.read_text(encoding="utf-8") if cpuid_path.exists() else ""
            return proc, path.read_text(encoding="utf-8"), cpuid

    def test_antidetect_gates_every_behavior_on_the_cloak_registry(self):
        proc, patched, cpuid = self.run_patch(ANTIDETECT, X86_FIXTURE)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        # Per-VM registry + helpers, and teardown cleanup.
        for sym in ("realpc_cloak_vms", "bool realpc_is_cloaked(struct kvm *kvm)",
                    "void realpc_set_cloaked(struct kvm *kvm)",
                    "void realpc_clear_cloaked(struct kvm *kvm)"):
            self.assertIn(sym, patched)
        self.assertIn("realpc_clear_cloaked(kvm);", patched)  # in kvm_arch_destroy_vm
        # Hypercall #UD only for a cloaked VM; stock Xen/Hyper-V paths preserved.
        self.assertIn("kvm_xen_hypercall(vcpu)", patched)
        self.assertIn("kvm_hv_hypercall(vcpu)", patched)
        self.assertIn("realpc_is_cloaked(vcpu->kvm) &&", patched)
        self.assertIn("kvm_queue_exception(vcpu, UD_VECTOR)", patched)
        self.assertIn("realpc_is_cloaked(emul_to_vcpu(ctxt)->kvm)", patched)
        self.assertIn("ctxt->exception.vector = UD_VECTOR", patched)
        self.assertIn('MODULE_INFO(realpc, "antidetect")', patched)
        # Non-cloaked guests keep the stock native paths (we insert, not replace).
        self.assertIn("return X86EMUL_CONTINUE", patched)
        # MSR #GP gated on cloak + guest-only.
        self.assertIn("realpc_kvm_msr_gp", patched)
        self.assertIn("realpc_is_cloaked(vcpu->kvm) &&", patched)
        self.assertIn("msr_info->index >= 0x4b564d00", patched)
        self.assertIn("msr_info->index <= 0x4b564dff", patched)
        self.assertIn("!msr_info->host_initiated", patched)
        self.assertLess(patched.index("realpc_kvm_msr_gp"), patched.index("switch (msr_info->index)"))
        # T2: cloaked VMs disable the FIX_HYPERCALL_INSN quirk (wrong-vendor hypercall -> #UD),
        # set inside realpc_set_cloaked so it is gated to the cloak registry.
        self.assertIn("kvm->arch.disabled_quirks |= KVM_X86_QUIRK_FIX_HYPERCALL_INSN", patched)
        self.assertLess(patched.index("void realpc_set_cloaked"),
                        patched.index("kvm->arch.disabled_quirks |= KVM_X86_QUIRK_FIX_HYPERCALL_INSN"))
        # cpuid.c: detect+strip the marker, then hide only when cloaked.
        self.assertIn("realpc_cloak_marker", cpuid)
        self.assertIn("entry->function == 0x4F4C5043", cpuid)
        self.assertIn("realpc_set_cloaked(vcpu->kvm);", cpuid)
        # The marker is REMOVED from the cpuid array (not zeroed): zeroing left a stray
        # function=0 duplicate that corrupted CPUID emulation and bootlooped the UEFI loader.
        self.assertIn("vcpu->arch.cpuid_nent--;", cpuid)
        self.assertNotIn("memset(entry, 0, sizeof(*entry));", cpuid)
        self.assertIn("if (realpc_is_cloaked(vcpu->kvm)) {", cpuid)
        self.assertIn("best->ecx &= ~BIT(31);", cpuid)
        self.assertIn("entry->function == KVM_CPUID_SIGNATURE", cpuid)
        self.assertIn("entry->function == KVM_CPUID_FEATURES", cpuid)
        # The marker is detected before the gated hiding runs.
        self.assertLess(cpuid.index("realpc_cloak_marker"), cpuid.index("best->ecx &= ~BIT(31);"))

    def test_antidetect_cpuid_strip_works_on_kernel_65_layout(self):
        # 6.5 has no cpu_caps memset anchor; the injector must fall back to guest_supported_xcr0
        # and still compile (it declares its own i/entry in a nested scope -- the function only
        # declares `best`). This guards the kernel-6.5 build path (GVT-g host).
        proc, _, cpuid = self.run_patch(ANTIDETECT, X86_FIXTURE, CPUID_AFTER_SET_FIXTURE_65)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("realpc_cloak_marker", cpuid)
        self.assertIn("entry->function == 0x4F4C5043", cpuid)
        self.assertIn("best->ecx &= ~BIT(31);", cpuid)
        self.assertIn("entry->function == KVM_CPUID_SIGNATURE", cpuid)
        # Inserted after the function's declarations, before the 6.5 anchor statement.
        self.assertLess(cpuid.index("realpc_cloak_marker"),
                        cpuid.index("vcpu->arch.guest_supported_xcr0 ="))
        # Brings its own loop locals, since 6.5 does not declare i/entry in this function.
        self.assertIn("struct kvm_cpuid_entry2 *entry, *best;", cpuid)
        # Still a single application (idempotence marker present exactly once).
        self.assertEqual(cpuid.count("realpc_cloak_marker"), 1)

    def test_antidetect_sets_dr6_b0_on_singlestep_for_cloaked_vm(self):
        # T3: kvm_vcpu_do_singlestep must fold the matching guest code-breakpoint bits into the
        # single-step #DB payload for a cloaked VM, so DR6 carries BS|Bn as on bare metal (closes
        # the vmaware VM::TRAP tell: guest 0xffff4ff0 BS-only -> 0xffff4ff1 BS|B0).
        proc, patched, _ = self.run_patch(ANTIDETECT, X86_FIXTURE)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("realpc_singlestep_bp", patched)
        # The stock DR6_BS-only queue site is replaced, not duplicated.
        self.assertNotIn("\tkvm_queue_exception_p(vcpu, DB_VECTOR, DR6_BS);", patched)
        self.assertIn("kvm_queue_exception_p(vcpu, DB_VECTOR, realpc_db6);", patched)
        # Breakpoint bits computed with the same helper/mask KVM uses for the guest dr7 path,
        # gated on cloak and only for enabled, non-inhibited breakpoints.
        self.assertIn("realpc_db6 |= kvm_vcpu_check_hw_bp(kvm_get_linear_rip(vcpu), 0,", patched)
        self.assertIn("(vcpu->arch.dr7 & DR7_BP_EN_MASK) &&", patched)
        self.assertIn("!kvm_is_code_breakpoint_inhibited(vcpu)", patched)
        ss = patched.index("realpc_singlestep_bp, T3")
        self.assertIn("realpc_is_cloaked(vcpu->kvm)", patched[ss:ss + 800])
        # Forward prototype for the static helper, emitted before the do_singlestep definition so
        # the call compiles regardless of where the kernel defines it (pve 7.0.14 defines it below).
        self.assertIn("static bool kvm_is_code_breakpoint_inhibited(struct kvm_vcpu *vcpu);", patched)
        self.assertLess(
            patched.index("static bool kvm_is_code_breakpoint_inhibited(struct kvm_vcpu *vcpu);"),
            patched.index("static int kvm_vcpu_do_singlestep(struct kvm_vcpu *vcpu)\n{"))
        # The host-debugger single-step branch is left untouched.
        self.assertIn("kvm_run->debug.arch.dr6 = DR6_BS | DR6_ACTIVE_LOW;", patched)
        self.assertIn("kvm_run->exit_reason = KVM_EXIT_DEBUG;", patched)

    def test_antidetect_supports_legacy_msr_handler(self):
        legacy = X86_FIXTURE.replace(
            "int kvm_get_msr_common(", "static int kvm_get_msr(", 1,
        )
        proc, patched, _ = self.run_patch(ANTIDETECT, legacy)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("realpc_kvm_msr_gp", patched)
        self.assertLess(patched.index("realpc_kvm_msr_gp"), patched.index("switch (msr_info->index)"))

    def test_antidetect_rejects_unknown_msr_handler_without_writing(self):
        broken = X86_FIXTURE.replace("int kvm_get_msr_common(", "int unrelated_msr_handler(", 1)
        proc, result, cpuid = self.run_patch(ANTIDETECT, broken)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("Cannot find kvm_get_msr_common or legacy kvm_get_msr", proc.stderr)
        self.assertEqual(result, broken)
        self.assertEqual(cpuid, CPUID_AFTER_SET_FIXTURE)

    def test_antidetect_is_idempotent(self):
        first, patched, cpuid = self.run_patch(ANTIDETECT, X86_FIXTURE)
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        second, again, cpuid_again = self.run_patch(ANTIDETECT, patched, cpuid)
        self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
        self.assertEqual(patched, again)
        self.assertEqual(cpuid, cpuid_again)
        self.assertEqual(cpuid_again.count("realpc_cloak_marker"), 1)

    def test_antidetect_failure_does_not_write_partial_patch(self):
        broken = X86_FIXTURE.replace(
            "static int emulator_fix_hypercall(struct x86_emulate_ctxt *ctxt)\n{",
            "static int emulator_fix_hypercall(struct x86_emulate_ctxt *ctxt);\n/*",
            1,
        )
        proc, result, _ = self.run_patch(ANTIDETECT, broken)
        self.assertNotEqual(proc.returncode, 0)
        self.assertEqual(result, broken)

    def test_antidetect_cpuid_failure_does_not_write_partial_patch(self):
        broken = CPUID_AFTER_SET_FIXTURE.replace("void kvm_vcpu_after_set_cpuid", "void missing", 1)
        proc, result, cpuid = self.run_patch(ANTIDETECT, X86_FIXTURE, broken)
        self.assertNotEqual(proc.returncode, 0)
        self.assertEqual(result, X86_FIXTURE)
        self.assertEqual(cpuid, broken)

    def test_jitter_is_default_off_and_avoids_uint_wraparound(self):
        proc, patched, _ = self.run_patch(JITTER, CPUID_FIXTURE)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("static unsigned int realpc_cpuid_jitter;", patched)
        self.assertIn("if (likely(!max))", patched)
        self.assertIn("budget = (u64)get_random_u32() % ((u64)max + 1);", patched)
        self.assertNotIn("get_random_u32() % (max + 1)", patched)
        self.assertIn("\n\trealpc_cpuid_delay();\n\treturn rv;", patched)

    def test_jitter_is_idempotent(self):
        first, patched, _ = self.run_patch(JITTER, CPUID_FIXTURE)
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        second, again, _ = self.run_patch(JITTER, patched)
        self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
        self.assertEqual(patched, again)


if __name__ == "__main__":
    unittest.main()
