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
/* Legacy VGA register window inside the MMIO BAR (offset == native port). */
#define AST_VGA_IO_LO       0x3b0
#define AST_VGA_IO_HI       0x3e0   /* exclusive */

struct ASTVGAState {
    PCIDevice dev;
    VGACommonState vga;
    MemoryRegion mmio;
    bool trace;
    char *logpath;        /* trace sink file; NULL/"" => stderr (lost under PVE) */
    FILE *logfp;          /* opened in realize when trace + logpath set */
    uint16_t subvendor;   /* default Dell 0x1028 */
    uint16_t subdevice;   /* default 0x09a6      */
    uint8_t  revision;    /* default 0x02        */
    unsigned cfg_log;     /* PCI config-space trace line budget (deep-trace) */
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

static void ast_log(ASTVGAState *s, const char *dir, hwaddr off,
                    unsigned size, uint64_t val, bool mapped)
{
    FILE *fp = ast_fp(s);
    fprintf(fp, "[ast-vga] %s off=0x%05x sz=%u val=0x%0*" PRIx64 "%s\n",
            dir, (unsigned)off, size, size * 2, val, mapped ? "" : " (unmapped)");
    fflush(fp);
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
    }
    if (s->trace) {
        ast_log(s, "R", addr, size, ret, ast_is_vga_port(addr));
    }
    return ret;
}

static void ast_vga_mmio_write(void *opaque, hwaddr addr, uint64_t val,
                               unsigned size)
{
    ASTVGAState *s = opaque;

    if (s->trace) {
        ast_log(s, "W", addr, size, val, ast_is_vga_port(addr));
    }
    if (ast_is_vga_port(addr)) {
        for (unsigned i = 0; i < size; i++) {
            vga_ioport_write(&s->vga, addr + i, (val >> (8 * i)) & 0xff);
        }
    }
    /* Non-VGA offsets (2D engine / straps) are logged and ignored in T1. */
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

    /* BAR0: linear framebuffer (prefetchable), as on real AST. */
    pci_register_bar(dev, 0, PCI_BASE_ADDRESS_MEM_PREFETCH, &vga->vram);

    /* BAR1: MMIO register aperture; VGA ports mirrored at offset 0x3C0. */
    memory_region_init_io(&s->mmio, OBJECT(dev), &ast_vga_mmio_ops, s,
                          "ast-vga.mmio", AST_VGA_MMIO_SIZE);
    pci_register_bar(dev, 1, PCI_BASE_ADDRESS_SPACE_MEMORY, &s->mmio);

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
                "vgamem=%uMB bar1-mmio=0x%x trace=on features=cfgtrace\n",
                s->revision, s->subvendor, s->subdevice,
                s->vga.vram_size_mb, AST_VGA_MMIO_SIZE);
        fflush(ast_fp(s));
    }
}

static void ast_vga_reset(DeviceState *dev)
{
    ASTVGAState *s = AST_VGA(PCI_DEVICE(dev));
    vga_common_reset(&s->vga);
    /* T2: seed AST-extended CRTC strap registers here once the trace names them. */
}

static const Property ast_vga_properties[] = {
    DEFINE_PROP_UINT32("vgamem_mb", ASTVGAState, vga.vram_size_mb, 16),
    DEFINE_PROP_BOOL("trace", ASTVGAState, trace, false),
    DEFINE_PROP_STRING("logfile", ASTVGAState, logpath),
    DEFINE_PROP_UINT16("subsys-vendor", ASTVGAState, subvendor, 0x1028),
    DEFINE_PROP_UINT16("subsys-id", ASTVGAState, subdevice, 0x09a6),
    DEFINE_PROP_UINT8("revision", ASTVGAState, revision, 0x02),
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
