/*
 * ast-vga: bounded ASPEED AST2000/2500-identity display device for QEMU 11.1.
 *
 * Purpose (realpc-clean-build, GPU-detection class): present a PCI display
 * adapter that the real signed ASPEED WHQL driver (astkmd.sys, "ASPEED Graphics
 * Family(WDDM)") binds to AND initialises healthy, so the guest shows a genuine
 * vendor GPU with a signed driver instead of a Basic Display Adapter / "virtual
 * GPU" tell. Opt-in per VM via `-device ast-vga` (never host-wide).
 *
 * Design: this is a THIN extension of QEMU's VGA core (vga.c / VGACommonState),
 * NOT a full AST2500 chip model. Static analysis of astkmd.sys shows init touches
 * only the standard VGA register set plus AST-extended CRTC indices (>= 0x80),
 * reached through an MMIO window at BAR offset 0x3C0-0x3DF (legacy VGA ports
 * mirrored into MMIO). No 2D engine, XDMA or hardware cursor is exercised in the
 * display-only path. The VGA core already:
 *   - handles CRTC/SEQ/GR/ATTR/MISC/DAC/status at their native port numbers,
 *   - stores and returns CRTC extended indices (cr[256]) -> scratch-backed
 *     read-modify-write for the AST-extended registers,
 *   - implements the DAC palette path (gamma / CM_GAMMA_RAMP).
 * So this device only adds: the AST PCI identity, the MMIO register window at
 * 0x3C0, and an MMIO access trace to find where the driver bails during bring-up.
 *
 * T1 skeleton: get the driver talking to the device and log every register touch.
 * Strap/lock refinement (T2) is driven by the captured trace.
 */
#include "qemu/osdep.h"
#include "hw/pci/pci.h"
#include "hw/pci/pci_device.h"
#include "hw/core/qdev-properties.h"
#include "migration/vmstate.h"
#include "vga_int.h"
#include "ui/console.h"
#include "qemu/module.h"
#include "qom/object.h"

#define TYPE_AST_VGA "ast-vga"
OBJECT_DECLARE_SIMPLE_TYPE(ASTVGAState, AST_VGA)

/* AST MMIO register BAR: real AST2500 exposes a 128 KiB register aperture. */
#define AST_VGA_MMIO_SIZE   0x20000
/* Option-ROM (video BIOS): real AST cards carry a VBIOS; astkmd reads it in
 * StartDevice. We present a minimal valid PCI expansion ROM so the ROM BAR
 * sizes non-zero and the driver can read a signed image + the 0x0EF1 marker. */
#define AST_VGA_ROM_SIZE    0x10000   /* ROM BAR aperture (64 KiB) */
#define AST_VGA_ROM_IMG     512       /* valid image bytes (1 x 512 block) */
#define AST_ROM_LOG_MAX     48        /* ROM read trace budget */
/* Legacy VGA register window inside the MMIO BAR (offset == native port). */
#define AST_VGA_IO_LO       0x3b0
#define AST_VGA_IO_HI       0x3e0   /* exclusive */
#define AST_VGA_IO_SIZE     (AST_VGA_IO_HI - AST_VGA_IO_LO)
#define AST_REG_LOG_MAX     6000      /* register-trace budget (PIO + MMIO window) */

struct ASTVGAState {
    PCIDevice dev;
    VGACommonState vga;
    MemoryRegion mmio;
    bool trace;
    char *logpath;        /* trace sink file; NULL/"" => stderr (lost under PVE) */
    FILE *logfp;          /* opened in realize when trace + logpath set */
    uint16_t subvendor;   /* default Dell 0x1028 */
    uint16_t subdevice;   /* default 0x09a6      */
    uint8_t  revision;    /* default 0x30 = AST2500 silicon rev */
    unsigned cfg_log;     /* PCI config-space trace line budget (deep-trace) */
    bool optionrom;       /* present a VBIOS option-ROM BAR (default true) */
    MemoryRegion rom;     /* option-ROM region on the ROM BAR */
    unsigned rom_reads;   /* ROM read trace budget */
    uint8_t rom_img[AST_VGA_ROM_IMG];   /* VBIOS stub, built in realize */
    MemoryRegion pio;     /* overlay over legacy VGA ports to trace port-I/O */
    unsigned reg_log;     /* register-trace budget (shared PIO + MMIO window) */
    bool dac_noted;       /* collapsed the DAC-palette/status spam to one line */
};

static const VMStateDescription vmstate_ast_vga = {
    .name = "ast-vga",
    .version_id = 1,
    .minimum_version_id = 1,
    .fields = (const VMStateField[]) {
        VMSTATE_PCI_DEVICE(dev, ASTVGAState),
        VMSTATE_STRUCT(vga, ASTVGAState, 0, vmstate_vga_common, VGACommonState),
        VMSTATE_END_OF_LIST()
    }
};

static inline bool ast_is_vga_port(hwaddr addr)
{
    return addr >= AST_VGA_IO_LO && addr < AST_VGA_IO_HI;
}

/* Trace sink: a file if configured (survives PVE, which drops QEMU runtime
 * stderr), else stderr. Flushed per line so nothing is lost on a guest hang. */
static FILE *ast_fp(ASTVGAState *s)
{
    return s->logfp ? s->logfp : stderr;
}

/* Name a legacy VGA port and, for the index/data pairs, the current index the
 * core has latched -- so the trace reads "CRTC[0x81]=.." instead of a bare
 * port number. *idx is the register index for data ports, else -1. */
static const char *ast_vga_regname(ASTVGAState *s, uint32_t port, int *idx)
{
    *idx = -1;
    switch (port) {
    case 0x3c4: return "SEQ.idx";
    case 0x3c5: *idx = s->vga.sr_index; return "SEQ";
    case 0x3ce: return "GR.idx";
    case 0x3cf: *idx = s->vga.gr_index; return "GR";
    case 0x3b4: case 0x3d4: return "CRTC.idx";
    case 0x3b5: case 0x3d5: *idx = s->vga.cr_index; return "CRTC";
    case 0x3c0: return "ATTR";
    case 0x3c2: return "MISC.w";
    case 0x3cc: return "MISC.r";
    case 0x3c6: return "DACMASK";
    case 0x3c7: return "DAC.rdidx";
    case 0x3c8: return "DAC.wridx";
    case 0x3c9: return "DAC.data";
    case 0x3ba: case 0x3da: return "STATUS";
    default:    return "port";
    }
}

/* Log one access to the legacy VGA register window (used by both the PIO
 * overlay and the BAR1 MMIO mirror). Bulk DAC-palette and status-polling
 * traffic is collapsed to a single note so it cannot crowd out the SEQ/CRTC/
 * extended-register accesses (and reads) where the driver actually decides. */
static void ast_reg_log(ASTVGAState *s, const char *bus, const char *rw,
                        uint32_t port, uint64_t val, unsigned size)
{
    int idx;
    const char *name;

    if (port == 0x3c8 || port == 0x3c9 || port == 0x3ba || port == 0x3da) {
        if (!s->dac_noted) {
            fprintf(ast_fp(s),
                    "[ast-vga] (DAC-palette / status traffic suppressed)\n");
            fflush(ast_fp(s));
            s->dac_noted = true;
        }
        return;
    }
    if (s->reg_log >= AST_REG_LOG_MAX) {
        return;
    }
    name = ast_vga_regname(s, port, &idx);
    if (idx >= 0) {
        fprintf(ast_fp(s), "[ast-vga] %s-%s %s[0x%02x]=0x%0*" PRIx64 "\n",
                bus, rw, name, idx, size * 2, val);
    } else {
        fprintf(ast_fp(s), "[ast-vga] %s-%s %s(0x%03x)=0x%0*" PRIx64 "\n",
                bus, rw, name, port, size * 2, val);
    }
    fflush(ast_fp(s));
    s->reg_log++;
}

/* Full log for a BAR1 MMIO access OUTSIDE the legacy VGA window: these are the
 * AST-specific registers (2D engine / SCU / straps) -- rare and important, so
 * never suppressed or budgeted. */
static void ast_mmio_log(ASTVGAState *s, const char *rw, hwaddr off,
                         unsigned size, uint64_t val)
{
    fprintf(ast_fp(s), "[ast-vga] MMIO-%s off=0x%05x sz=%u val=0x%0*" PRIx64 "\n",
            rw, (unsigned)off, size, size * 2, val);
    fflush(ast_fp(s));
}

static uint64_t ast_vga_mmio_read(void *opaque, hwaddr addr, unsigned size)
{
    ASTVGAState *s = opaque;
    uint64_t ret = 0;

    if (ast_is_vga_port(addr)) {
        /* VGA registers are byte-wide; assemble wider reads little-endian. */
        for (unsigned i = 0; i < size; i++) {
            ret |= (uint64_t)(vga_ioport_read(&s->vga, addr + i) & 0xff) << (8 * i);
        }
        if (s->trace) {
            ast_reg_log(s, "MMIO", "R", (uint32_t)addr, ret, size);
        }
    } else if (s->trace) {
        ast_mmio_log(s, "R", addr, size, ret);
    }
    return ret;
}

static void ast_vga_mmio_write(void *opaque, hwaddr addr, uint64_t val,
                               unsigned size)
{
    ASTVGAState *s = opaque;

    if (ast_is_vga_port(addr)) {
        if (s->trace) {
            ast_reg_log(s, "MMIO", "W", (uint32_t)addr, val, size);
        }
        for (unsigned i = 0; i < size; i++) {
            vga_ioport_write(&s->vga, addr + i, (val >> (8 * i)) & 0xff);
        }
    } else if (s->trace) {
        /* Non-VGA offsets (2D engine / SCU / straps): logged, ignored in T1. */
        ast_mmio_log(s, "W", addr, size, val);
    }
}

static const MemoryRegionOps ast_vga_mmio_ops = {
    .read = ast_vga_mmio_read,
    .write = ast_vga_mmio_write,
    .valid.min_access_size = 1,
    .valid.max_access_size = 4,
    .impl.min_access_size = 1,
    .impl.max_access_size = 4,
    .endianness = DEVICE_LITTLE_ENDIAN,
};

/*
 * Deep-trace (T2 diagnosis): the driver Code-43s without ever touching our MMIO
 * BAR, so instrument the PCI config space to see what it DOES touch first --
 * whether the BARs get assigned/enabled and whether it probes the expansion-ROM
 * BAR (0x30) for a video BIOS. Pure instrumentation: config access is forwarded
 * unchanged to the PCI defaults, so device behaviour is identical to before.
 */
#define AST_CFG_LOG_MAX 64

/* Annotate config offsets that matter for bring-up; empty string otherwise. */
static const char *ast_cfg_note(uint32_t addr, int len)
{
    uint32_t end = addr + (unsigned)len;   /* exclusive */
    if (addr < 0x08 && end > 0x04) return " [command/status]";
    if (addr < 0x34 && end > 0x30) return " [rom-bar]";
    if (addr < 0x28 && end > 0x10) return " [bar]";
    if (addr < 0x40 && end > 0x3c) return " [intr]";
    return "";
}

static uint32_t ast_vga_config_read(PCIDevice *d, uint32_t addr, int len)
{
    ASTVGAState *s = AST_VGA(d);
    uint32_t val = pci_default_read_config(d, addr, len);

    if (s->trace) {
        const char *note = ast_cfg_note(addr, len);
        /* Key offsets always; other reads up to a budget (full-config scans
         * repeat and would otherwise flood the trace). */
        if (note[0] || s->cfg_log < AST_CFG_LOG_MAX) {
            fprintf(ast_fp(s),
                    "[ast-vga] cfg-rd off=0x%02x len=%d val=0x%0*x%s\n",
                    addr, len, len * 2, val, note);
            fflush(ast_fp(s));
            s->cfg_log++;
        }
    }
    return val;
}

static void ast_vga_config_write(PCIDevice *d, uint32_t addr, uint32_t val,
                                 int len)
{
    ASTVGAState *s = AST_VGA(d);

    if (s->trace) {
        /* Writes are few (BAR programming, command enable) -- always log. */
        fprintf(ast_fp(s),
                "[ast-vga] cfg-wr off=0x%02x len=%d val=0x%0*x%s\n",
                addr, len, len * 2, val, ast_cfg_note(addr, len));
        fflush(ast_fp(s));
    }
    pci_default_write_config(d, addr, val, len);
}

/*
 * Option-ROM (video BIOS) stub. The deep-trace showed the driver fully
 * configures the device (BARs mapped, memory enabled) then Code-43s WITHOUT
 * touching the MMIO BAR, while the ROM BAR sizes to 0 -- i.e. the device
 * advertises no VBIOS. ASPEED's WDDM miniport reads the VBIOS in StartDevice,
 * so present a minimal valid PCI expansion ROM: 0x55AA header, a safe retf
 * init entry, and a PCIR data structure naming 1A03:2000 (display class), plus
 * the 0x0EF1 soft-gate marker. Checksummed so the whole image sums to 0.
 */
static void ast_build_rom(ASTVGAState *s)
{
    uint8_t *r = s->rom_img;
    unsigned i, sum = 0;

    memset(r, 0, AST_VGA_ROM_IMG);
    r[0x00] = 0x55; r[0x01] = 0xAA;   /* ROM signature */
    r[0x02] = 0x01;                   /* image size: 1 x 512-byte block */
    r[0x03] = 0xCB;                   /* init entry = retf (safe if executed) */
    r[0x18] = 0x20; r[0x19] = 0x00;   /* pointer to PCIR structure (-> 0x20) */
    r[0x1A] = 0xF1; r[0x1B] = 0x0E;   /* 0x0EF1 vendor soft-gate marker (LE) */

    /* PCIR data structure at offset 0x20. */
    r[0x20] = 'P'; r[0x21] = 'C'; r[0x22] = 'I'; r[0x23] = 'R';
    r[0x24] = 0x03; r[0x25] = 0x1A;   /* vendor ID 0x1A03 (ASPEED) */
    r[0x26] = 0x00; r[0x27] = 0x20;   /* device ID 0x2000           */
    r[0x2A] = 0x18; r[0x2B] = 0x00;   /* PCIR struct length = 24     */
    r[0x2C] = 0x00;                   /* PCIR revision               */
    r[0x2D] = 0x00; r[0x2E] = 0x00; r[0x2F] = 0x03;  /* class: VGA display */
    r[0x30] = 0x01; r[0x31] = 0x00;   /* image length = 1 block      */
    r[0x34] = 0x00;                   /* code type = x86 PC-AT       */
    r[0x35] = 0x80;                   /* indicator: last image       */

    /* Checksum: image must sum to 0 (mod 256); fix up the final byte. */
    for (i = 0; i < AST_VGA_ROM_IMG - 1; i++) {
        sum += r[i];
    }
    r[AST_VGA_ROM_IMG - 1] = (uint8_t)(0u - sum);
}

static uint64_t ast_vga_rom_read(void *opaque, hwaddr addr, unsigned size)
{
    ASTVGAState *s = opaque;
    uint64_t ret = 0;

    for (unsigned i = 0; i < size; i++) {
        hwaddr off = addr + i;
        if (off < AST_VGA_ROM_IMG) {
            ret |= (uint64_t)s->rom_img[off] << (8 * i);
        }
    }
    if (s->trace && s->rom_reads < AST_ROM_LOG_MAX) {
        fprintf(ast_fp(s), "[ast-vga] ROM-rd off=0x%05x sz=%u val=0x%0*" PRIx64 "\n",
                (unsigned)addr, size, size * 2, ret);
        fflush(ast_fp(s));
        s->rom_reads++;
    }
    return ret;
}

static void ast_vga_rom_write(void *opaque, hwaddr addr, uint64_t val,
                              unsigned size)
{
    /* Read-only ROM: ignore writes (log the attempt once). */
    ASTVGAState *s = opaque;
    if (s->trace && s->rom_reads < AST_ROM_LOG_MAX) {
        fprintf(ast_fp(s), "[ast-vga] ROM-wr off=0x%05x sz=%u val=0x%0*" PRIx64
                " (ignored)\n", (unsigned)addr, size, size * 2, val);
        fflush(ast_fp(s));
        s->rom_reads++;
    }
}

static const MemoryRegionOps ast_vga_rom_ops = {
    .read = ast_vga_rom_read,
    .write = ast_vga_rom_write,
    .valid.min_access_size = 1,
    .valid.max_access_size = 4,
    .impl.min_access_size = 1,
    .impl.max_access_size = 4,
    .endianness = DEVICE_LITTLE_ENDIAN,
};

/*
 * Legacy VGA port-I/O trace. The config-space path is exhausted (device is
 * fully, correctly configured) yet the driver Code-43s without touching the
 * MMIO register BAR. The one register path we could not yet see is legacy
 * port-I/O (ports 0x3b0-0x3df) -- register init at offset 0x3C0 is a VGA port.
 * This overlay sits at higher priority over the standard VGA ports, logs each
 * access and forwards to the same vga_ioport_* handlers the core registered,
 * so behaviour is unchanged. Input-status polling (0x3ba/0x3da) is forwarded
 * but not logged, to keep the meaningful index/data accesses in the budget.
 */
static uint64_t ast_vga_pio_read(void *opaque, hwaddr addr, unsigned size)
{
    ASTVGAState *s = opaque;
    uint32_t port = AST_VGA_IO_LO + (uint32_t)addr;
    uint64_t ret = 0;

    for (unsigned i = 0; i < size; i++) {
        ret |= (uint64_t)(vga_ioport_read(&s->vga, port + i) & 0xff) << (8 * i);
    }
    if (s->trace) {
        ast_reg_log(s, "PIO", "R", port, ret, size);
    }
    return ret;
}

static void ast_vga_pio_write(void *opaque, hwaddr addr, uint64_t val,
                              unsigned size)
{
    ASTVGAState *s = opaque;
    uint32_t port = AST_VGA_IO_LO + (uint32_t)addr;

    if (s->trace) {
        ast_reg_log(s, "PIO", "W", port, val, size);
    }
    for (unsigned i = 0; i < size; i++) {
        vga_ioport_write(&s->vga, port + i, (val >> (8 * i)) & 0xff);
    }
}

static const MemoryRegionOps ast_vga_pio_ops = {
    .read = ast_vga_pio_read,
    .write = ast_vga_pio_write,
    .valid.min_access_size = 1,
    .valid.max_access_size = 4,
    .impl.min_access_size = 1,
    .impl.max_access_size = 4,
    .endianness = DEVICE_LITTLE_ENDIAN,
};

static void ast_vga_realize(PCIDevice *dev, Error **errp)
{
    ASTVGAState *s = AST_VGA(dev);
    VGACommonState *vga = &s->vga;

    if (!vga_common_init(vga, OBJECT(dev), errp)) {
        return;
    }
    vga_init(vga, OBJECT(dev), pci_address_space(dev),
             pci_address_space_io(dev), true);
    vga->con = qemu_graphic_console_create(DEVICE(dev), 0, vga->hw_ops, vga);

    /* PCI identity: ASPEED Graphics (matches astgr.inf PCI\VEN_1A03&DEV_2000). */
    pci_set_byte(&dev->config[PCI_REVISION_ID], s->revision);
    pci_set_word(&dev->config[PCI_SUBSYSTEM_VENDOR_ID], s->subvendor);
    pci_set_word(&dev->config[PCI_SUBSYSTEM_ID], s->subdevice);

    /* Declare an interrupt (INTA). A real GPU always has one; DXGK refuses to
     * start a display adapter with no interrupt resource, which Code-43s the
     * driver before it ever maps the register BAR. We never assert it. */
    pci_set_byte(&dev->config[PCI_INTERRUPT_PIN], 0x01);

    /* BAR0: linear framebuffer (prefetchable), as on real AST. */
    pci_register_bar(dev, 0, PCI_BASE_ADDRESS_MEM_PREFETCH, &vga->vram);

    /* BAR1: MMIO register aperture; VGA ports mirrored at offset 0x3C0. */
    memory_region_init_io(&s->mmio, OBJECT(dev), &ast_vga_mmio_ops, s,
                          "ast-vga.mmio", AST_VGA_MMIO_SIZE);
    pci_register_bar(dev, 1, PCI_BASE_ADDRESS_SPACE_MEMORY, &s->mmio);

    /* Overlay the legacy VGA ports with a tracing region (higher priority),
     * forwarding to the core handlers the above vga_init() registered. */
    memory_region_init_io(&s->pio, OBJECT(dev), &ast_vga_pio_ops, s,
                          "ast-vga.pio", AST_VGA_IO_SIZE);
    memory_region_add_subregion_overlap(pci_address_space_io(dev),
                                        AST_VGA_IO_LO, &s->pio, 10);

    /* ROM BAR: present a VBIOS so the driver's StartDevice can read it. */
    if (s->optionrom) {
        ast_build_rom(s);
        memory_region_init_io(&s->rom, OBJECT(dev), &ast_vga_rom_ops, s,
                              "ast-vga.rom", AST_VGA_ROM_SIZE);
        pci_register_bar(dev, PCI_ROM_SLOT, 0, &s->rom);
    }

    if (s->trace) {
        if (s->logpath && s->logpath[0]) {
            s->logfp = fopen(s->logpath, "a");  /* NULL on failure -> stderr */
        }
        /* Realize marker: its presence proves the device instantiated and
         * tracing is live. If the log then shows no R/W lines, the guest
         * driver failed before touching our register BAR (a BAR/resource
         * issue), not on a register value. */
        fprintf(ast_fp(s),
                "[ast-vga] realize id=1a03:2000 rev=0x%02x subsys=%04x:%04x "
                "vgamem=%uMB bar1-mmio=0x%x optionrom=%s "
                "trace=on features=cfgtrace+rom+intx+regtrace+straps\n",
                s->revision, s->subvendor, s->subdevice,
                s->vga.vram_size_mb, AST_VGA_MMIO_SIZE,
                s->optionrom ? "on" : "off");
        fflush(ast_fp(s));
    }
}

static void ast_vga_reset(DeviceState *dev)
{
    ASTVGAState *s = AST_VGA(PCI_DEVICE(dev));
    vga_common_reset(&s->vga);
    /* T2 (first pass): seed AST-extended CRTC straps so the driver's chip-
     * detection reads return sane, non-zero values instead of 0. The VGA core
     * stores extended CRTC indices (>=0x80) in cr[] and returns what we seed
     * until the guest writes them. These are best-guess AST2500 values; the
     * register trace confirms exactly which indices the driver reads and what
     * it expects, so they are easy to correct. Standard VGA ignores cr[>=0x80].
     */
    s->vga.cr[0x80] = 0xA8;   /* extended-register lock: "unlocked" key value */
    s->vga.cr[0x99] = 0x02;   /* VRAM-size strap (guess: ~16 MB)              */
    s->vga.cr[0x9a] = 0x02;
    s->vga.cr[0xaa] = 0x30;   /* silicon-revision scratch = AST2500           */
    s->vga.cr[0xd0] = 0x01;   /* VGA/chip scratch: non-zero = present         */
    s->vga.cr[0xd1] = 0x01;
}

static const Property ast_vga_properties[] = {
    DEFINE_PROP_UINT32("vgamem_mb", ASTVGAState, vga.vram_size_mb, 16),
    DEFINE_PROP_BOOL("trace", ASTVGAState, trace, false),
    DEFINE_PROP_BOOL("optionrom", ASTVGAState, optionrom, true),
    DEFINE_PROP_STRING("logfile", ASTVGAState, logpath),
    DEFINE_PROP_UINT16("subsys-vendor", ASTVGAState, subvendor, 0x1028),
    DEFINE_PROP_UINT16("subsys-id", ASTVGAState, subdevice, 0x09a6),
    DEFINE_PROP_UINT8("revision", ASTVGAState, revision, 0x30),
};

static void ast_vga_class_init(ObjectClass *klass, const void *data)
{
    DeviceClass *dc = DEVICE_CLASS(klass);
    PCIDeviceClass *k = PCI_DEVICE_CLASS(klass);

    k->realize = ast_vga_realize;
    k->config_read = ast_vga_config_read;    /* deep-trace: log config-space */
    k->config_write = ast_vga_config_write;
    k->vendor_id = PCI_VENDOR_ID_ASPEED;   /* 0x1a03 */
    k->device_id = 0x2000;                 /* AST2000 "ASPEED Graphics Family" */
    k->class_id = PCI_CLASS_DISPLAY_VGA;
    dc->vmsd = &vmstate_ast_vga;
    dc->hotpluggable = false;
    device_class_set_props(dc, ast_vga_properties);
    device_class_set_legacy_reset(dc, ast_vga_reset);
    set_bit(DEVICE_CATEGORY_DISPLAY, dc->categories);
}

static const TypeInfo ast_vga_type_info = {
    .name = TYPE_AST_VGA,
    .parent = TYPE_PCI_DEVICE,
    .instance_size = sizeof(ASTVGAState),
    .class_init = ast_vga_class_init,
    .interfaces = (const InterfaceInfo[]) {
        { INTERFACE_CONVENTIONAL_PCI_DEVICE },
        { },
    },
};

static void ast_vga_register_types(void)
{
    type_register_static(&ast_vga_type_info);
}

type_init(ast_vga_register_types)
