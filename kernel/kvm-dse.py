#!/usr/bin/env python3
"""realpc Build B: host-side DSE write-zero for a per-VM opted-in Windows guest.

Companion to kvm-antidetect.py. Where that script makes a VM look bare-metal, this one
disables Driver Signature Enforcement for a VM that opted in, so a (later) rebranded
unsigned WDDM driver loads through normal PnP with NO guest-side edits.

MECHANISM (write-zero, the user-mode threat model). The patched kvm.ko, from inside the
guest's own CPUID VM-exit, locates CI!g_CiOptions and writes 0 to it (real DSE off). It does
NOT hide the change from a kernel memory scanner -- that would only matter against kernel
anti-cheat, which is explicitly OUT OF SCOPE here. An EPT read-trap (return 0 without touching
memory) can be layered on later if that scope ever changes.

PER-VM GATING. Same model as realpc-cloak: a dedicated marker CPUID leaf
(function 0x4F4C5044, eax 0x52504332 = "RPC2") that our patched QEMU adds only when the
per-VM property `realpc-dse=on` is set. kvm.ko records the VM, strips the marker, and acts on
that VM alone. A VM without the marker is never touched.

LOCATE (build-independent for ntoskrnl, pinned for ci.dll). On each CPUID exit of an opted-in
VM, in the guest's current CR3: read MSR_LSTAR -> scan down for the ntoskrnl 'MZ'/'PE' image
whose export name is "ntoskrnl.exe" -> resolve its PsLoadedModuleList export -> walk
KLDR_DATA_TABLE_ENTRY for ci.dll -> ci.dll DllBase. Only ci.dll's internal offsets are pinned
to the known build (10.0.19041.3636): g_CiOptions at RVA 0x3a2d0, with a validation signature
`89 0D 6F 44 FF FF` at RVA 0x45e5b (the CipInitialize store site). The zero is written ONLY
when that signature matches -- otherwise the patch refuses and never guesses (fail-closed).

HVCI. Under HVCI/VBS, enforcement lives in securekernel (VTL1), so zeroing VTL0 ci.dll is a
no-op -- which is simply NO-GO, never harmful. HVCI must be OFF; realpc-setup.sh warns, and
this patch cannot and does not claim to detect it.

usage: kvm-dse.py path/to/arch/x86/kvm/x86.c   (edits x86.c and sibling cpuid.c; idempotent)
"""
import re
import sys
from pathlib import Path

MARKER_FUNCTION = "0x4F4C5044"
MARKER_EAX = "0x52504332"

path = sys.argv[1]
src = open(path).read()
original_src = src
cpuid_path = Path(path).with_name("cpuid.c")
cpuid = cpuid_path.read_text()
original_cpuid = cpuid


def find_body_open_brace(text, signature):
    """Index of the opening brace of the DEFINITION of `signature` (skips a forward decl)."""
    pos = 0
    while True:
        i = text.index(signature, pos)
        after = text[i + len(signature):]
        m = re.match(r"\s*", after)
        if after[m.end():m.end() + 1] == "{":
            return text.index("{", i)
        pos = i + len(signature)


def insert_at_body_start(text, signature, code, label):
    brace = find_body_open_brace(text, signature)
    print(f"gated {label}")
    return text[:brace + 1] + "\n" + code + text[brace + 1:]


# ----------------------------------------------------------------------------------------
# x86.c: the DSE engine. Placed just before kvm_emulate_hypercall's definition, where every
# API it uses (kvm_read_guest/kvm_write_guest/kvm_read_cr3/kvm_get_msr/MSR_LSTAR) is already
# declared. All guest access goes through kvm_{read,write}_guest, which bounds-check the GPA
# against the memslots -- this code never dereferences a host pointer derived from guest data.
DSE_SRC = r"""
/* realpc_dse_engine_start */
/* ====================================================================================
 * realpc DSE (Build B, write-zero): locate CI!g_CiOptions in an opted-in guest and clear it.
 * Gated per-VM on the realpc-dse marker (cpuid.c). Fail-closed: no write without the pinned
 * build signature. One-shot per VM; re-verified cheaply until done, then inert.
 * ==================================================================================== */
#define REALPC_DSE_MAX 64

/* ci.dll 10.0.19041.3636 -- the only pinned, build-specific offsets. */
#define REALPC_CI_G_CIOPTIONS_RVA 0x3a2d0u  /* g_CiOptions (DSE policy word) */
#define REALPC_CI_SIG_RVA         0x45e5bu  /* CipInitialize store site, for validation */
static const u8 realpc_ci_sig[6] = { 0x89, 0x0d, 0x6f, 0x44, 0xff, 0xff };

/* KLDR_DATA_TABLE_ENTRY field offsets (Windows 10/11 x64, stable). */
#define REALPC_KLDR_DLLBASE  0x30
#define REALPC_KLDR_BASENAME 0x58  /* UNICODE_STRING { u16 Length; u16 Max; u32 pad; u64 Buffer } */

#define REALPC_PHYS_MASK 0x000ffffffffff000ULL

static DEFINE_SPINLOCK(realpc_dse_lock);
static struct kvm *realpc_dse_vms[REALPC_DSE_MAX];
static bool  realpc_dse_done[REALPC_DSE_MAX];  /* permanently stop (gave up / refused) */
static u64   realpc_dse_ntos[REALPC_DSE_MAX];
static u64   realpc_dse_ci[REALPC_DSE_MAX];
static u64   realpc_dse_ticks[REALPC_DSE_MAX];
/* Fast host-wide gate: when no VM has opted in, realpc_is_dse() returns on a single atomic
 * read, so the CPUID hot path costs ~nothing for every normal guest. */
static atomic_t realpc_dse_active = ATOMIC_INIT(0);

bool realpc_is_dse(struct kvm *kvm)
{
	int i;
	bool found = false;
	unsigned long flags;

	if (!atomic_read(&realpc_dse_active))
		return false;
	spin_lock_irqsave(&realpc_dse_lock, flags);
	for (i = 0; i < REALPC_DSE_MAX; i++)
		if (realpc_dse_vms[i] == kvm) {
			found = true;
			break;
		}
	spin_unlock_irqrestore(&realpc_dse_lock, flags);
	return found;
}

void realpc_set_dse(struct kvm *kvm)
{
	int i, slot = -1;
	unsigned long flags;

	spin_lock_irqsave(&realpc_dse_lock, flags);
	for (i = 0; i < REALPC_DSE_MAX; i++) {
		if (realpc_dse_vms[i] == kvm) {
			slot = -2;
			break;
		}
		if (!realpc_dse_vms[i] && slot < 0)
			slot = i;
	}
	if (slot >= 0) {
		realpc_dse_vms[slot] = kvm;
		realpc_dse_done[slot] = false;
		realpc_dse_ntos[slot] = 0;
		realpc_dse_ci[slot] = 0;
		realpc_dse_ticks[slot] = 0;
		atomic_inc(&realpc_dse_active);
	}
	spin_unlock_irqrestore(&realpc_dse_lock, flags);
}

void realpc_clear_dse(struct kvm *kvm)
{
	int i;
	unsigned long flags;

	spin_lock_irqsave(&realpc_dse_lock, flags);
	for (i = 0; i < REALPC_DSE_MAX; i++)
		if (realpc_dse_vms[i] == kvm) {
			realpc_dse_vms[i] = NULL;
			realpc_dse_done[i] = false;
			realpc_dse_ntos[i] = 0;
			realpc_dse_ci[i] = 0;
			realpc_dse_ticks[i] = 0;
			atomic_dec(&realpc_dse_active);
		}
	spin_unlock_irqrestore(&realpc_dse_lock, flags);
}

/* Walk the guest 4-level page tables (from CR3) to translate a kernel VA to a GPA. Handles
 * 1G/2M/4K. Present bit checked at every level. Returns false on any unmapped level, so a VA
 * that is not mapped in the current CR3 (e.g. a KPTI user CR3) simply fails and the caller
 * retries on a later kernel-context CPUID. */
static bool realpc_gva_to_gpa(struct kvm *kvm, u64 cr3, u64 gva, gpa_t *out)
{
	u64 tbl = cr3 & REALPC_PHYS_MASK;
	u64 e;

	if (kvm_read_guest(kvm, tbl + ((gva >> 39) & 0x1ff) * 8, &e, 8) || !(e & 1))
		return false;
	tbl = e & REALPC_PHYS_MASK;
	if (kvm_read_guest(kvm, tbl + ((gva >> 30) & 0x1ff) * 8, &e, 8) || !(e & 1))
		return false;
	if (e & (1ULL << 7)) {               /* 1 GiB page */
		*out = (e & 0x000fffffc0000000ULL) | (gva & 0x3fffffff);
		return true;
	}
	tbl = e & REALPC_PHYS_MASK;
	if (kvm_read_guest(kvm, tbl + ((gva >> 21) & 0x1ff) * 8, &e, 8) || !(e & 1))
		return false;
	if (e & (1ULL << 7)) {               /* 2 MiB page */
		*out = (e & 0x000fffffffe00000ULL) | (gva & 0x1fffff);
		return true;
	}
	tbl = e & REALPC_PHYS_MASK;
	if (kvm_read_guest(kvm, tbl + ((gva >> 12) & 0x1ff) * 8, &e, 8) || !(e & 1))
		return false;
	*out = (e & REALPC_PHYS_MASK) | (gva & 0xfff);
	return true;
}

/* Read `len` bytes from a guest VA, translating page by page (handles page crossings). */
static bool realpc_read_gva(struct kvm *kvm, u64 cr3, u64 gva, void *buf, unsigned int len)
{
	u8 *p = buf;

	while (len) {
		gpa_t gpa;
		unsigned int n = 0x1000 - (unsigned int)(gva & 0xfff);

		if (n > len)
			n = len;
		if (!realpc_gva_to_gpa(kvm, cr3, gva, &gpa))
			return false;
		if (kvm_read_guest(kvm, gpa, p, n))
			return false;
		gva += n;
		p += n;
		len -= n;
	}
	return true;
}

/* Export directory RVA (DataDirectory[0]) of a PE32+ image at base. 0 on failure. */
static u32 realpc_pe_export_rva(struct kvm *kvm, u64 cr3, u64 base)
{
	u16 mz, magic;
	u32 lfanew, sig, exp_rva;

	if (!realpc_read_gva(kvm, cr3, base, &mz, 2) || mz != 0x5a4d)
		return 0;
	if (!realpc_read_gva(kvm, cr3, base + 0x3c, &lfanew, 4) || lfanew > 0x1000)
		return 0;
	if (!realpc_read_gva(kvm, cr3, base + lfanew, &sig, 4) || sig != 0x00004550)
		return 0;
	if (!realpc_read_gva(kvm, cr3, base + lfanew + 0x18, &magic, 2) || magic != 0x20b)
		return 0;  /* PE32+ only */
	if (!realpc_read_gva(kvm, cr3, base + lfanew + 0x88, &exp_rva, 4))
		return 0;
	return exp_rva;
}

/* True if the image's own export-directory Name equals `want` (case-insensitive). */
static bool realpc_module_is(struct kvm *kvm, u64 cr3, u64 base, const char *want)
{
	u32 exp_rva, name_rva;
	char nm[32];
	int i;

	exp_rva = realpc_pe_export_rva(kvm, cr3, base);
	if (!exp_rva)
		return false;
	if (!realpc_read_gva(kvm, cr3, base + exp_rva + 0x0c, &name_rva, 4) || !name_rva)
		return false;
	if (!realpc_read_gva(kvm, cr3, base + name_rva, nm, sizeof(nm)))
		return false;
	nm[sizeof(nm) - 1] = 0;
	for (i = 0; nm[i]; i++)
		if (nm[i] >= 'A' && nm[i] <= 'Z')
			nm[i] += 32;
	return !strcmp(nm, want);
}

/* Resolve a named export of the image at base. Returns true + the export RVA. */
static bool realpc_find_export(struct kvm *kvm, u64 cr3, u64 base, const char *want, u32 *rva)
{
	u32 exp_rva, nnames, func_rva, name_rva, ord_rva, i;

	exp_rva = realpc_pe_export_rva(kvm, cr3, base);
	if (!exp_rva)
		return false;
	if (!realpc_read_gva(kvm, cr3, base + exp_rva + 0x18, &nnames, 4) ||
	    !realpc_read_gva(kvm, cr3, base + exp_rva + 0x1c, &func_rva, 4) ||
	    !realpc_read_gva(kvm, cr3, base + exp_rva + 0x20, &name_rva, 4) ||
	    !realpc_read_gva(kvm, cr3, base + exp_rva + 0x24, &ord_rva, 4))
		return false;
	if (nnames > 0x10000)
		nnames = 0x10000;
	for (i = 0; i < nnames; i++) {
		u32 nrva, frva;
		u16 ord;
		char nm[40];

		if (!realpc_read_gva(kvm, cr3, base + name_rva + i * 4, &nrva, 4))
			return false;
		if (!realpc_read_gva(kvm, cr3, base + nrva, nm, sizeof(nm)))
			continue;
		nm[sizeof(nm) - 1] = 0;
		if (strcmp(nm, want))
			continue;
		if (!realpc_read_gva(kvm, cr3, base + ord_rva + i * 2, &ord, 2))
			return false;
		if (!realpc_read_gva(kvm, cr3, base + func_rva + ord * 4, &frva, 4))
			return false;
		*rva = frva;
		return true;
	}
	return false;
}

/* From a kernel-mode anchor VA (the guest RIP at a ring-0 CPUID, inside ntoskrnl or a
 * driver) scan DOWN for the ntoskrnl image base, verified by its export name. ntoskrnl is
 * normally the lowest-loaded kernel module, so a downward scan from any driver reaches it. */
static bool realpc_find_ntos(struct kvm *kvm, u64 cr3, u64 anchor, u64 *ntos)
{
	u64 page = anchor & ~0xfffULL;
	int i;

	for (i = 0; i < 0x8000; i++, page -= 0x1000) {
		u16 mz;

		if (!realpc_read_gva(kvm, cr3, page, &mz, 2) || mz != 0x5a4d)
			continue;
		if (realpc_module_is(kvm, cr3, page, "ntoskrnl.exe")) {
			*ntos = page;
			return true;
		}
	}
	return false;
}

/* Walk nt!PsLoadedModuleList for ci.dll; return its DllBase. */
static bool realpc_find_ci(struct kvm *kvm, u64 cr3, u64 ntos, u64 *ci_base)
{
	u32 pll_rva;
	u64 head, cur, flink;
	int i;

	if (!realpc_find_export(kvm, cr3, ntos, "PsLoadedModuleList", &pll_rva))
		return false;
	head = ntos + pll_rva;
	if (!realpc_read_gva(kvm, cr3, head, &flink, 8))
		return false;
	cur = flink;
	for (i = 0; i < 512 && cur && cur != head; i++) {
		u64 dllbase, namebuf;
		u16 namelen, wname[64];
		char aname[64];
		int j, n;

		if (!realpc_read_gva(kvm, cr3, cur + REALPC_KLDR_DLLBASE, &dllbase, 8) ||
		    !realpc_read_gva(kvm, cr3, cur + REALPC_KLDR_BASENAME, &namelen, 2) ||
		    !realpc_read_gva(kvm, cr3, cur + REALPC_KLDR_BASENAME + 8, &namebuf, 8))
			break;
		n = namelen / 2;
		if (n > 63)
			n = 63;
		if (n > 0 && namebuf && realpc_read_gva(kvm, cr3, namebuf, wname, n * 2)) {
			for (j = 0; j < n; j++) {
				u16 c = wname[j];

				if (c >= 'A' && c <= 'Z')
					c += 32;
				aname[j] = (c < 128) ? (char)c : '?';
			}
			aname[n] = 0;
			if (!strcmp(aname, "ci.dll")) {
				*ci_base = dllbase;
				return true;
			}
		}
		if (!realpc_read_gva(kvm, cr3, cur, &flink, 8))  /* InLoadOrderLinks.Flink */
			break;
		cur = flink;
	}
	return false;
}

void realpc_dse_tick(struct kvm_vcpu *vcpu)
{
	struct kvm *kvm = vcpu->kvm;
	unsigned long flags;
	int i, slot = -1;
	bool stop;
	u64 ntos, ci, ticks, cr3;
	gpa_t gpa = 0;
	u32 opt = 0;

	spin_lock_irqsave(&realpc_dse_lock, flags);
	for (i = 0; i < REALPC_DSE_MAX; i++)
		if (realpc_dse_vms[i] == kvm) {
			slot = i;
			break;
		}
	if (slot < 0) {
		spin_unlock_irqrestore(&realpc_dse_lock, flags);
		return;
	}
	stop = realpc_dse_done[slot];
	ntos = realpc_dse_ntos[slot];
	ci = realpc_dse_ci[slot];
	ticks = realpc_dse_ticks[slot]++;
	spin_unlock_irqrestore(&realpc_dse_lock, flags);

	if (stop)
		return;

	cr3 = kvm_read_cr3(vcpu);
	if (!cr3)
		return;

	/* Stage 1: find ntoskrnl (expensive scan, throttled). Give up (not a Windows guest)
	 * after a bounded number of attempts -- fail-closed, never guesses. */
	if (!ntos) {
		u64 rip;

		if (ticks & 0xff)                 /* throttle the image scan */
			return;
		if (ticks > (256ULL * 256))       /* ~256 scans, still no ntoskrnl */
			goto give_up;
		rip = kvm_rip_read(vcpu);
		if ((rip >> 48) != 0xffff)        /* need a ring-0 (kernel) RIP to anchor */
			return;
		if (!realpc_find_ntos(kvm, cr3, rip, &ntos))
			return;
		spin_lock_irqsave(&realpc_dse_lock, flags);
		if (realpc_dse_vms[slot] == kvm)
			realpc_dse_ntos[slot] = ntos;
		spin_unlock_irqrestore(&realpc_dse_lock, flags);
		pr_info("realpc-dse: kvm %p ntoskrnl base %llx (rip %llx)\n", kvm, ntos, rip);
	}

	/* ntoskrnl known: run the rest only every 64th CPUID (cheap, still catches g_CiOptions
	 * soon after CipInitialize sets it). */
	if (ticks & 0x3f)
		return;

	/* Stage 2: find ci.dll and validate the pinned build signature, once. */
	if (!ci) {
		u8 sig[6];

		if (!realpc_find_ci(kvm, cr3, ntos, &ci))   /* not loaded / wrong CR3 yet */
			return;
		if (!realpc_read_gva(kvm, cr3, ci + REALPC_CI_SIG_RVA, sig, 6) ||
		    memcmp(sig, realpc_ci_sig, 6)) {
			pr_warn("realpc-dse: kvm %p ci.dll %llx signature mismatch -- refusing (need 10.0.19041.3636)\n",
				kvm, ci);
			goto give_up;
		}
		spin_lock_irqsave(&realpc_dse_lock, flags);
		if (realpc_dse_vms[slot] == kvm)
			realpc_dse_ci[slot] = ci;
		spin_unlock_irqrestore(&realpc_dse_lock, flags);
		pr_info("realpc-dse: kvm %p ci.dll %llx located, arming g_CiOptions (RVA 0x%x)\n",
			kvm, ci, (unsigned int)REALPC_CI_G_CIOPTIONS_RVA);
	}

	/* Stage 3: keep g_CiOptions at 0. An early-boot read of 0 is NOT final -- CipInitialize
	 * may not have written the enforced value yet -- so we do NOT latch on a zero: we zero it
	 * whenever it is nonzero. This also self-heals any later re-init. */
	if (!realpc_gva_to_gpa(kvm, cr3, ci + REALPC_CI_G_CIOPTIONS_RVA, &gpa))
		return;
	if (kvm_read_guest(kvm, gpa, &opt, 4))
		return;
	if (opt) {
		u32 zero = 0;

		if (!kvm_write_guest(kvm, gpa, &zero, 4))
			pr_info("realpc-dse: kvm %p g_CiOptions %x -> 0 (ci %llx gpa %llx) DSE OFF\n",
				kvm, opt, ci, (u64)gpa);
	}
	return;

give_up:
	spin_lock_irqsave(&realpc_dse_lock, flags);
	if (realpc_dse_vms[slot] == kvm)
		realpc_dse_done[slot] = true;
	spin_unlock_irqrestore(&realpc_dse_lock, flags);
}

"""

DSE_PROTOS = (
    "/* realpc_dse_prototypes */\n"
    "bool realpc_is_dse(struct kvm *kvm);\n"
    "void realpc_set_dse(struct kvm *kvm);\n"
    "void realpc_clear_dse(struct kvm *kvm);\n"
    "void realpc_dse_tick(struct kvm_vcpu *vcpu);\n\n"
)

if "realpc DSE (Build B" in src:
    print("already patched (x86.c):", path)
else:
    # Place the engine just before kvm_emulate_hypercall's definition.
    _sig = "int kvm_emulate_hypercall(struct kvm_vcpu *vcpu)"
    _brace = find_body_open_brace(src, _sig)
    _def = src.rindex(_sig, 0, _brace)
    _line = src.rfind("\n", 0, _def) + 1
    src = src[:_line] + DSE_SRC + src[_line:]
    print("inserted DSE engine before kvm_emulate_hypercall")

    # Drop the VM from the DSE registry on teardown (next to realpc_clear_cloaked if present).
    src = insert_at_body_start(
        src,
        "void kvm_arch_destroy_vm(struct kvm *kvm)",
        "\trealpc_clear_dse(kvm);\n",
        "kvm_arch_destroy_vm (realpc_clear_dse)",
    )

    # Forward prototypes for the 4 non-static DSE functions, placed before BOTH the engine
    # block (which defines them -- a definition is not its own prototype under
    # -Werror=missing-prototypes) and kvm_arch_destroy_vm (which calls realpc_clear_dse).
    # Anchor on the engine's sentinel so the protos always precede the definitions.
    if "realpc_dse_prototypes" not in src:
        cands = [p for p in (src.find("/* realpc_dse_engine_start */"),
                             src.find("void kvm_arch_destroy_vm(struct kvm *kvm)")) if p >= 0]
        if not cands:
            raise SystemExit("Cannot place realpc DSE prototypes: no anchor found")
        proto_at = src.rfind("\n", 0, min(cands)) + 1
        src = src[:proto_at] + DSE_PROTOS + src[proto_at:]

# ----------------------------------------------------------------------------------------
# cpuid.c: detect the realpc-dse marker (record + strip), and trigger the one-shot per CPUID.
if "realpc_dse_marker" in cpuid:
    print("already patched (cpuid.c):", cpuid_path)
else:
    signature = "void kvm_vcpu_after_set_cpuid(struct kvm_vcpu *vcpu)"
    function_pos = cpuid.find(signature)
    if function_pos < 0:
        raise SystemExit("Cannot find kvm_vcpu_after_set_cpuid")
    # Kernel-version-independent anchor: 7.0.x zeroes cpu_caps here, 6.5 (no cpu_caps) assigns
    # guest_supported_xcr0. Both sit right after the function's local declarations.
    anchor = next((c for c in (
        "\tmemset(vcpu->arch.cpu_caps, 0, sizeof(vcpu->arch.cpu_caps));",
        "\tvcpu->arch.guest_supported_xcr0 =",
    ) if cpuid.find(c, function_pos) >= 0), None)
    if anchor is None:
        raise SystemExit("Cannot find kvm_vcpu_after_set_cpuid initialization anchor")
    anchor_pos = cpuid.find(anchor, function_pos)
    marker = (
        # Own scope with our own locals: 6.5 declares only `best` in this function; declaring
        # i/entry here compiles on both kernels (harmless shadow on 7.0.x; no -Wshadow in KVM).
        "\t{\n"
        "\tint i;\n"
        "\tstruct kvm_cpuid_entry2 *entry;\n"
        "\t/* realpc_dse_marker: QEMU adds CPUID leaf " + MARKER_FUNCTION + " (eax " + MARKER_EAX
        + ") only when\n"
        "\t * the per-VM realpc-dse property is set. Record the VM for the DSE write-zero, then\n"
        "\t * strip the marker so the guest never sees it (shift the tail down, shrink nent). */\n"
        "\textern void realpc_set_dse(struct kvm *kvm);\n"
        "\tfor (i = 0; i < vcpu->arch.cpuid_nent; i++) {\n"
        "\t\tentry = &vcpu->arch.cpuid_entries[i];\n"
        "\t\tif (entry->function == " + MARKER_FUNCTION + " && entry->eax == " + MARKER_EAX + ") {\n"
        "\t\t\trealpc_set_dse(vcpu->kvm);\n"
        "\t\t\tmemmove(entry, entry + 1,\n"
        "\t\t\t        (vcpu->arch.cpuid_nent - i - 1) * sizeof(*entry));\n"
        "\t\t\tvcpu->arch.cpuid_nent--;\n"
        "\t\t\ti--;\n"
        "\t\t\tcontinue;\n"
        "\t\t}\n"
        "\t}\n"
        "\t}\n"
        "\n"
    )
    cpuid = cpuid[:anchor_pos] + marker + cpuid[anchor_pos:]

    # The one-shot trigger: on every CPUID exit of an opted-in VM, try to locate-and-zero.
    cpuid = insert_at_body_start(
        cpuid,
        "int kvm_emulate_cpuid(struct kvm_vcpu *vcpu)",
        "\t/* realpc DSE: one-shot locate-and-zero of CI!g_CiOptions for a DSE-opted guest.\n"
        "\t * Fast-gated by an atomic when no VM opted in, so normal guests pay ~nothing. */\n"
        "\t{\n"
        "\t\textern bool realpc_is_dse(struct kvm *kvm);\n"
        "\t\textern void realpc_dse_tick(struct kvm_vcpu *vcpu);\n"
        "\t\tif (realpc_is_dse(vcpu->kvm))\n"
        "\t\t\trealpc_dse_tick(vcpu);\n"
        "\t}\n",
        "kvm_emulate_cpuid (realpc DSE trigger)",
    )

# Validate and write both files only after both are prepared.
if src != original_src:
    open(path, "w").write(src)
    print("done:", path)
if cpuid != original_cpuid:
    cpuid_path.write_text(cpuid)
    print("done:", cpuid_path)
