#!/bin/bash
# strong-vmvga-ids.sh - rebrand the vmvga (VMware SVGA II) PCI identity to a non-VMware GPU, so
# the guest and vmaware see a different video card instead of "VMware SVGA". Values come from
# config.env (exported by build.sh): VMVGA_VENDOR_ID, VMVGA_DEVICE_ID, VMVGA_SUBSYS_VENDOR,
# VMVGA_SUBSYS_DEVICE. The guest's rebranded vm3d driver must match these IDs.
#
# Run from the QEMU tree root, AFTER the vmvga files are copied in (build.sh does this). Revision
# is left at 0x00 (the rebranded INF matches REV_00). Every edit is verified: a missing anchor
# stops the build.
#
# Version: 1.0.0
set -euo pipefail

f=hw/display/vmware_vga.c
[ -f "$f" ] || { echo "strong-vmvga-ids.sh ERROR: missing $f (run after the vmvga copy)" >&2; exit 1; }
: "${VMVGA_VENDOR_ID:?set in config.env}" "${VMVGA_DEVICE_ID:?}" \
  "${VMVGA_SUBSYS_VENDOR:?}" "${VMVGA_SUBSYS_DEVICE:?}"

S() {
  local expr=$1 before
  before=$(md5sum < "$f")
  sed -i "$expr" "$f"
  [ "$before" != "$(md5sum < "$f")" ] || { echo "strong-vmvga-ids.sh ERROR: no match: $expr" >&2; exit 1; }
}

# The LHS (k->vendor_id = ...) pins each edit to the PCIDeviceClass init assignment, not to any
# other use of PCI_VENDOR_ID_VMWARE in the SVGA register logic.
S "s/k->vendor_id = PCI_VENDOR_ID_VMWARE;/k->vendor_id = ${VMVGA_VENDOR_ID};/"
S "s/k->device_id = PCI_DEVICE_ID_VMWARE_SVGA2;/k->device_id = ${VMVGA_DEVICE_ID};/"
S "s/k->subsystem_vendor_id = PCI_VENDOR_ID_VMWARE;/k->subsystem_vendor_id = ${VMVGA_SUBSYS_VENDOR};/"
S "s/k->subsystem_id = PCI_DEVICE_ID_VMWARE_SVGA2;/k->subsystem_id = ${VMVGA_SUBSYS_DEVICE};/"

echo "strong-vmvga-ids.sh: vmvga PCI identity -> ${VMVGA_VENDOR_ID}:${VMVGA_DEVICE_ID} subsys ${VMVGA_SUBSYS_VENDOR}:${VMVGA_SUBSYS_DEVICE} (rev 0x00)"
