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
    uint16_t subvendor;   /* default Dell 0x1028 */
    uint16_t subdevice;   /* default 0x09a6      */
    uint8_t  revision;    /* default 0x02        */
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
        fprintf(stderr, "[ast-vga] R off=0x%05x sz=%u => 0x%0*" PRIx64 "%s\n",
                (unsigned)addr, size, size * 2, ret,
                ast_is_vga_port(addr) ? "" : " (unmapped)");
    }
    return ret;
}

static void ast_vga_mmio_write(void *opaque, hwaddr addr, uint64_t val,
                               unsigned size)
{
    ASTVGAState *s = opaque;

    if (s->trace) {
        fprintf(stderr, "[ast-vga] W off=0x%05x sz=%u <= 0x%0*" PRIx64 "%s\n",
                (unsigned)addr, size, size * 2, val,
                ast_is_vga_port(addr) ? "" : " (unmapped)");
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
    DEFINE_PROP_UINT16("subsys-vendor", ASTVGAState, subvendor, 0x1028),
    DEFINE_PROP_UINT16("subsys-id", ASTVGAState, subdevice, 0x09a6),
    DEFINE_PROP_UINT8("revision", ASTVGAState, revision, 0x02),
};

static void ast_vga_class_init(ObjectClass *klass, const void *data)
{
    DeviceClass *dc = DEVICE_CLASS(klass);
    PCIDeviceClass *k = PCI_DEVICE_CLASS(klass);

    k->realize = ast_vga_realize;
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
