#!/usr/bin/env python3
import importlib.util
from pathlib import Path
import struct
import unittest

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("check_smbios", ROOT / "tests" / "check_smbios.py")
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


def smbios_2x_template():
    ep = bytearray(0x1f)
    ep[:4] = b"_SM_"
    ep[5] = 0x1f
    ep[6:8] = bytes((2, 8))
    ep[0x10:0x15] = b"_DMI_"
    struct.pack_into("<H", ep, 0x16, 40)
    struct.pack_into("<H", ep, 0x1c, 2)
    ep[0x1e] = 0x28
    return bytes(ep)


def smbios_3x_template():
    ep = bytearray(0x18)
    ep[:5] = b"_SM3_"
    ep[6] = 0x18
    ep[7:10] = bytes((3, 2, 0))
    struct.pack_into("<I", ep, 0x0c, 40)
    return bytes(ep)


class EntryPointTest(unittest.TestCase):
    def test_smbios_2x_template_and_final_checksums(self):
        template = smbios_2x_template()
        self.assertEqual(MODULE.entry_point_errors(template, 40, 2), [])
        final = MODULE.finalize_entry_point(template)
        self.assertEqual(sum(final) & 0xff, 0)
        self.assertEqual(sum(final[0x10:0x1f]) & 0xff, 0)
        self.assertEqual(MODULE.finalized_entry_point_errors(final, 40, 2), [])

    def test_smbios_2x_rejects_checksum_corruption(self):
        final = bytearray(MODULE.finalize_entry_point(smbios_2x_template()))
        final[7] = 3
        errors = MODULE.finalized_entry_point_errors(bytes(final), 40, 2)
        self.assertIn("SMBIOS 2.x entry-point checksum is invalid", errors)

    def test_smbios_3x_template_and_final_checksum(self):
        template = smbios_3x_template()
        self.assertEqual(MODULE.entry_point_errors(template, 40, 2), [])
        final = MODULE.finalize_entry_point(template)
        self.assertEqual(sum(final) & 0xff, 0)
        self.assertEqual(MODULE.finalized_entry_point_errors(final, 40, 2), [])

    def test_smbios_3x_rejects_checksum_corruption(self):
        final = bytearray(MODULE.finalize_entry_point(smbios_3x_template()))
        final[0x0c] ^= 1
        errors = MODULE.finalized_entry_point_errors(bytes(final), 40, 2)
        self.assertTrue(any("checksum" in error for error in errors))


def type8_table(internal_connector=0):
    ports = [
        ("J1A1", "PS/2 Keyboard", 0x0f, 0x0d),
        ("J1A2", "PS/2 Mouse", 0x0f, 0x0e),
        ("J2A1", "USB 3.2 Type-A 1", 0x12, 0x10),
        ("J2A2", "USB 3.2 Type-A 2", 0x12, 0x10),
        ("J3A1", "RJ-45 LAN", 0x0b, 0x1f),
        ("J4A1", "Line Out", 0x1f, 0x1d),
        ("J4A2", "Line In", 0x1f, 0x1d),
    ]
    records = []
    for instance, (internal, external, connector, port) in enumerate(ports):
        body = struct.pack("<BBHBBBBB", 8, 9, 0x800 + instance,
                           1, internal_connector, 2, connector, port)
        records.append(body + f"{internal}\0{external}\0\0".encode("ascii"))
    records.append(struct.pack("<BBH", 127, 4, 0xffff) + b"\0\0")
    return b"".join(records)


def type8_errors(raw):
    return [error for error in MODULE.audit_smbios(b"", raw, 32768, 1)
            if "type 8" in error]


class StructureTest(unittest.TestCase):
    def test_type8_uses_dmtf_reference_and_connector_offsets(self):
        self.assertEqual(type8_errors(type8_table()), [])

    def test_type8_rejects_nonzero_internal_connector(self):
        errors = type8_errors(type8_table(internal_connector=1))
        self.assertIn("SMBIOS type 8 instance 0 has an internal connector", errors)

    def test_extended_dimm_size_is_decoded_in_mib(self):
        record = {"body": bytearray(0x24)}
        struct.pack_into("<H", record["body"], 0x0c, 0x7fff)
        struct.pack_into("<I", record["body"], 0x20, 32768)
        self.assertEqual(MODULE.dimm_size_mb(record), 32768)

    def test_parser_requires_end_of_table(self):
        with self.assertRaisesRegex(ValueError, "end-of-table"):
            MODULE.parse_structures(b"")

    def test_parser_rejects_data_after_end_marker(self):
        with self.assertRaisesRegex(ValueError, "continues after"):
            MODULE.parse_structures(b"\x7f\x04\x00\x7f\x00\x00" + b"\0")


if __name__ == "__main__":
    unittest.main()
