#!/usr/bin/env python3
"""Validate raw SMBIOS tables captured from QEMU fw_cfg.

QEMU supplies an entry-point template with zero checksums and address. Firmware fills those
fields before exposing it to a guest. This checker validates both real finalized entry points
and the exact template after applying the same finalization in the test harness.

usage: check_smbios.py FWCFG_DIR MEMORY_MB EXPECTED_DIMM_COUNT
"""
from pathlib import Path
import re
import struct
import sys


FORBIDDEN_TOKENS = re.compile(rb"QEMU|BOCHS|BXPC|SeaBIOS|EDK|OVMF", re.IGNORECASE)


def parse_structures(data):
    records = []
    offset = 0
    while offset < len(data):
        if offset + 4 > len(data):
            raise ValueError(f"truncated SMBIOS header at 0x{offset:x}")
        kind, length = data[offset], data[offset + 1]
        if length < 4 or offset + length > len(data):
            raise ValueError(f"invalid SMBIOS type {kind} length at 0x{offset:x}")
        strings_start = offset + length
        end = data.find(b"\0\0", strings_start)
        if end < 0:
            raise ValueError(f"unterminated SMBIOS type {kind} string set")
        string_data = data[strings_start:end]
        strings = ([part.decode("ascii", errors="strict") for part in string_data.split(b"\0")]
                   if string_data else [])
        records.append({
            "type": kind,
            "handle": struct.unpack_from("<H", data, offset + 2)[0],
            "body": data[offset:strings_start],
            "strings": strings,
            "raw": data[offset:end + 2],
        })
        offset = end + 2
        if kind == 127:
            if offset != len(data):
                raise ValueError("SMBIOS data continues after the end-of-table marker")
            break
    if not records or records[-1]["type"] != 127:
        raise ValueError("SMBIOS end-of-table marker is missing")
    return records


def finalize_entry_point(anchor, table_address=0x1000):
    """Fill address/checksums as firmware does for a QEMU fw_cfg entry-point template."""
    ep = bytearray(anchor)
    if ep.startswith(b"_SM_"):
        if len(ep) != 0x1f or ep[5] != 0x1f:
            raise ValueError("invalid SMBIOS 2.x entry-point length")
        struct.pack_into("<I", ep, 0x18, table_address)
        ep[4] = 0
        ep[0x15] = 0
        ep[0x15] = (-sum(ep[0x10:0x1f])) & 0xff
        ep[4] = (-sum(ep)) & 0xff
    elif ep.startswith(b"_SM3_"):
        if len(ep) != 0x18 or ep[6] != 0x18:
            raise ValueError("invalid SMBIOS 3.x entry-point length")
        struct.pack_into("<Q", ep, 0x10, table_address)
        ep[5] = 0
        ep[5] = (-sum(ep)) & 0xff
    else:
        raise ValueError("unknown SMBIOS entry-point signature")
    return bytes(ep)


def finalized_entry_point_errors(anchor, table_len, structure_count):
    errors = []
    if anchor.startswith(b"_SM_"):
        if len(anchor) != 0x1f or anchor[5] != 0x1f:
            return ["SMBIOS 2.x entry point has an invalid length"]
        if anchor[0x10:0x15] != b"_DMI_":
            errors.append("SMBIOS 2.x intermediate signature is missing")
        if sum(anchor) & 0xff:
            errors.append("SMBIOS 2.x entry-point checksum is invalid")
        if sum(anchor[0x10:0x1f]) & 0xff:
            errors.append("SMBIOS 2.x intermediate checksum is invalid")
        if struct.unpack_from("<H", anchor, 0x16)[0] != table_len:
            errors.append("SMBIOS 2.x table length differs from the raw table blob")
        if struct.unpack_from("<H", anchor, 0x1c)[0] != structure_count:
            errors.append("SMBIOS 2.x structure count differs from the raw table blob")
    elif anchor.startswith(b"_SM3_"):
        if len(anchor) != 0x18 or anchor[6] != 0x18:
            return ["SMBIOS 3.x entry point has an invalid length"]
        if sum(anchor) & 0xff:
            errors.append("SMBIOS 3.x entry-point checksum is invalid")
        if struct.unpack_from("<I", anchor, 0x0c)[0] < table_len:
            errors.append("SMBIOS 3.x maximum table size is smaller than the raw table blob")
    else:
        errors.append("SMBIOS entry-point signature is unknown")
    return errors


def entry_point_errors(anchor, table_len, structure_count):
    """Validate a final anchor, or finalize and validate QEMU's zero-checksum template."""
    if anchor.startswith(b"_SM_") and len(anchor) == 0x1f:
        if anchor[4] == 0 and anchor[0x15] == 0:
            anchor = finalize_entry_point(anchor)
    elif anchor.startswith(b"_SM3_") and len(anchor) == 0x18 and anchor[5] == 0:
        anchor = finalize_entry_point(anchor)
    return finalized_entry_point_errors(anchor, table_len, structure_count)


def table_string(record, offset):
    index = record["body"][offset]
    return record["strings"][index - 1] if 0 < index <= len(record["strings"]) else ""


def dimm_size_mb(record):
    body = record["body"]
    value = struct.unpack_from("<H", body, 0x0c)[0]
    if value == 0x7fff:
        if len(body) < 0x24:
            raise ValueError("type 17 extended size is truncated")
        return struct.unpack_from("<I", body, 0x20)[0]
    if value & 0x8000:
        return (value & 0x7fff) // 1024
    return value


def audit_smbios(anchor, table_data, memory_mb, expected_dimm_count):
    errors = []

    def require(condition, message):
        if not condition:
            errors.append(message)

    try:
        records = parse_structures(table_data)
    except (ValueError, UnicodeError) as exc:
        return [str(exc)]
    errors.extend(entry_point_errors(anchor, len(table_data), len(records)))

    by_type = {kind: [record for record in records if record["type"] == kind]
               for kind in {record["type"] for record in records}}
    handles = [record["handle"] for record in records]
    require(len(handles) == len(set(handles)), "SMBIOS structure handles are not unique")

    for kind in (8, 9, 11, 16, 17):
        require(kind in by_type, f"SMBIOS type {kind} is missing")

    expected_ports = [
        ("J1A1", "PS/2 Keyboard", 0x0f, 0x0d),
        ("J1A2", "PS/2 Mouse", 0x0f, 0x0e),
        ("J2A1", "USB 3.2 Type-A 1", 0x12, 0x10),
        ("J2A2", "USB 3.2 Type-A 2", 0x12, 0x10),
        ("J3A1", "RJ-45 LAN", 0x0b, 0x1f),
        ("J4A1", "Line Out", 0x1f, 0x1d),
        ("J4A2", "Line In", 0x1f, 0x1d),
    ]
    ports = by_type.get(8, [])
    require(len(ports) == len(expected_ports), "SMBIOS type 8 must contain seven default ports")
    for instance, (record, expected) in enumerate(zip(ports, expected_ports)):
        body = record["body"]
        require(len(body) == 0x09, f"SMBIOS type 8 instance {instance} has an invalid length")
        if len(body) != 0x09:
            continue
        actual = (table_string(record, 4), table_string(record, 6), body[7], body[8])
        require(actual == expected, f"SMBIOS type 8 instance {instance} has wrong DMTF fields")
        require(body[5] == 0, f"SMBIOS type 8 instance {instance} has an internal connector")
        require(record["handle"] == 0x800 + instance,
                f"SMBIOS type 8 instance {instance} has a wrong handle")

    expected_slots = [
        ("PCIEX16", 0xaa, 0x0d, 0x04, 0x04, 1),
        ("PCIEX1", 0xa6, 0x08, 0x03, 0x03, 2),
        ("M.2 Socket 3", 0x17, 0x0a, 0x03, 0x03, 3),
    ]
    slots = by_type.get(9, [])
    require(len(slots) == len(expected_slots), "SMBIOS type 9 must contain three default slots")
    for instance, (record, expected) in enumerate(zip(slots, expected_slots)):
        body = record["body"]
        require(len(body) >= 0x11, f"SMBIOS type 9 instance {instance} is truncated")
        if len(body) < 0x11:
            continue
        actual = (table_string(record, 4), body[5], body[6], body[7], body[8],
                  struct.unpack_from("<H", body, 9)[0])
        require(actual == expected, f"SMBIOS type 9 instance {instance} has wrong DMTF fields")
        require(record["handle"] == 0x900 + instance,
                f"SMBIOS type 9 instance {instance} has a wrong handle")

    oem = by_type.get(11, [])
    require(len(oem) == 1, "SMBIOS must contain exactly one type 11 record")
    if len(oem) == 1:
        record = oem[0]
        require(len(record["body"]) == 5 and record["body"][4] == 2,
                "SMBIOS type 11 must declare two OEM strings")
        require(len(record["strings"]) == 2 and all(record["strings"]),
                "SMBIOS type 11 must contain two nonempty OEM strings")

    arrays = by_type.get(16, [])
    dimms = by_type.get(17, [])
    require(len(arrays) == 1, "SMBIOS must contain exactly one type 16 memory array")
    require(len(dimms) == expected_dimm_count,
            f"SMBIOS must contain {expected_dimm_count} type 17 DIMMs, found {len(dimms)}")
    if len(arrays) == 1:
        body = arrays[0]["body"]
        require(len(body) >= 0x17, "SMBIOS type 16 is truncated")
        if len(body) >= 0x17:
            require(struct.unpack_from("<H", body, 0x0d)[0] == len(dimms),
                    "SMBIOS type 16 device count differs from the type 17 count")

    sizes = []
    for instance, record in enumerate(dimms):
        body = record["body"]
        require(len(body) >= 0x24, f"SMBIOS type 17 instance {instance} is truncated")
        if len(body) < 0x24:
            continue
        if arrays:
            require(struct.unpack_from("<H", body, 4)[0] == arrays[0]["handle"],
                    f"SMBIOS type 17 instance {instance} has a wrong array handle")
        try:
            sizes.append(dimm_size_mb(record))
        except ValueError as exc:
            errors.append(str(exc))
        for label, offset in (("serial", 0x18), ("asset", 0x19), ("bank", 0x11)):
            require(bool(table_string(record, offset)),
                    f"SMBIOS type 17 instance {instance} has an empty {label}")
    require(sizes and all(size == memory_mb // expected_dimm_count for size in sizes),
            f"SMBIOS DIMM sizes {sizes} do not match the selected module size")
    require(sum(sizes) == memory_mb,
            f"SMBIOS DIMM capacity {sum(sizes)} MiB differs from VM memory {memory_mb} MiB")

    raw_strings = b"\0".join(value.encode("ascii") for record in records
                             for value in record["strings"])
    match = FORBIDDEN_TOKENS.search(raw_strings)
    require(match is None, f"SMBIOS contains forbidden firmware token {match.group()!r}"
            if match else "unreachable")
    return errors


def main():
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    fw = Path(sys.argv[1])
    memory_mb = int(sys.argv[2])
    expected_dimm_count = int(sys.argv[3])
    if memory_mb <= 0 or expected_dimm_count <= 0 or memory_mb % expected_dimm_count:
        raise SystemExit("memory and DIMM count must be positive and evenly divisible")
    anchor = (fw / "etc_smbios_smbios-anchor").read_bytes()
    table_data = (fw / "etc_smbios_smbios-tables").read_bytes()
    errors = audit_smbios(anchor, table_data, memory_mb, expected_dimm_count)
    for error in errors:
        print("FAIL:", error)
    if errors:
        raise SystemExit(f"{len(errors)} SMBIOS check(s) failed")
    records = parse_structures(table_data)
    counts = {kind: sum(record["type"] == kind for record in records)
              for kind in sorted({record["type"] for record in records})}
    print("SMBIOS structure counts:", counts)
    print(f"PASS: SMBIOS 2.x/3.x checksums, types 8/9/11/16/17, and "
          f"{expected_dimm_count} x {memory_mb // expected_dimm_count} MiB DIMMs are coherent")


if __name__ == "__main__":
    main()
