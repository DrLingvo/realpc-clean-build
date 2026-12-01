#!/usr/bin/env python3
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]


class AcpiRecipeTest(unittest.TestCase):
    def test_waet_definition_and_emission_are_both_removed(self):
        recipe = (ROOT / "qemu" / "anti-detection.sh").read_text(encoding="utf-8")
        self.assertIn("sed -i '/^build_waet(/,/^}/d' hw/i386/acpi-build.c", recipe)
        self.assertIn("! grep -q 'build_waet' hw/i386/acpi-build.c", recipe)
        self.assertIn("-Werror=unused-function", recipe)

    def test_pcie_root_port_identity_is_rebranded_off_redhat(self):
        recipe = (ROOT / "qemu" / "anti-detection.sh").read_text(encoding="utf-8")
        # Pointed rebrand of the generic PCIe root port only (clears al-khaser VEN_1B36),
        # never the shared PCI_VENDOR_ID_REDHAT define that virtio/scsi/net also use.
        self.assertIn("gen_pcie_root_port.c", recipe)
        self.assertIn("k->device_id = 0x1901;", recipe)
        # The q35 pci-bridge (DEV_0001) also carries VEN_1B36 and is rebranded too.
        self.assertIn("pci_bridge_dev.c", recipe)
        self.assertIn("k->device_id = 0x244e;", recipe)
        # std-vga rebranded off QEMU 0x1234 to a real ASPEED VGA (display class untouched).
        self.assertIn("vga-pci.c", recipe)
        self.assertIn("k->vendor_id = 0x1a03;", recipe)

    def test_qtest_checks_actual_sensor_devices_not_unimplemented_template_ids(self):
        check = (ROOT / "tests" / "check.py").read_text(encoding="utf-8")
        self.assertIn('check(b"HSEN" in acpi', check)
        self.assertIn('"PNP0C0B"', check)
        for absent in ("PNP0C14", "PNP0C0C", "PNP0C0E", "PNP0D80"):
            self.assertNotIn(absent, check)


if __name__ == "__main__":
    unittest.main()
