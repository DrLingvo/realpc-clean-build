DefinitionBlock ("", "SSDT", 2, "ALASKA", "A M I   ", 0x00000001)
{
    // First CPU from QEMU's DSDT (\_SB.CPUS.C000, _HID ACPI0007); referenced by _PSL so the
    // thermal zones have a passive-cooling target and Windows lists them in the
    // ThermalZoneInformation performance counter.
    External (\_SB.CPUS.C000, DeviceObj)

    Scope (\_SB)
    {
        Device (HSEN)
        {
            Name (_HID, EisaId ("PNP0C02"))
            Name (_UID, "HWMON")
            Name (_STA, 0x0F)
            Name (_CRS, ResourceTemplate ()
            {
                IO (Decode16, 0x0610, 0x0610, 0x01, 0x20)
            })
            OperationRegion (HSIO, SystemIO, 0x0610, 0x20)
            Field (HSIO, DWordAcc, NoLock, Preserve)
            {
                TPCK,   32,
                TPCR,   32,
                FAN0,   32,
                FAN1,   32,
                FAN2,   32,
                FAN3,   32,
                VOLT,   32,
                STAT,   32
            }
        }

        // al-khaser's generic "ACPI table strings" check enumerates the RSDT/XSDT tables (not
        // the DSDT) and flags a VM when the expected motherboard device IDs are absent. QEMU puts
        // its power/sleep buttons only in the DSDT, so these IDs never appear in an enumerated
        // table. Declare them here as inert stubs (string _HID so the ID is ASCII-visible, _STA 0
        // so they do not activate or clash with the firmware's real objects).
        Device (RPIC) { Name (_HID, "PNP0000") Name (_STA, Zero) }
        Device (RPWB) { Name (_HID, "PNP0C0C") Name (_STA, Zero) }
        Device (RSLB) { Name (_HID, "PNP0C0E") Name (_STA, Zero) }
        Device (RWMI) { Name (_HID, "PNP0C14") Name (_STA, Zero) }
        Device (RPMC) { Name (_HID, "PNP0D80") Name (_STA, Zero) }
    }

    Scope (\_TZ)
    {
        Device (FAN0)
        {
            Name (_HID, EisaId ("PNP0C0B"))
            Name (_UID, "CPU-FAN")
            Name (_FIF, Package (0x04) { Zero, 0x32, 0x02, Zero })
            Method (_FST, 0, NotSerialized)
            {
                Local0 = \_SB.HSEN.FAN0
                If (Local0 == 0xFFFFFFFF) { Local0 = Zero }
                Local1 = Package (0x03) { Zero, 0x32, Zero }
                Local1 [0x02] = Local0
                Return (Local1)
            }
        }

        Device (FAN1)
        {
            Name (_HID, EisaId ("PNP0C0B"))
            Name (_UID, "SYS-FAN")
            Name (_FIF, Package (0x04) { Zero, 0x32, 0x02, Zero })
            Method (_FST, 0, NotSerialized)
            {
                Local0 = \_SB.HSEN.FAN1
                If (Local0 == 0xFFFFFFFF) { Local0 = Zero }
                Local1 = Package (0x03) { Zero, 0x32, Zero }
                Local1 [0x02] = Local0
                Return (Local1)
            }
        }

        ThermalZone (TZ00)
        {
            Method (_TMP, 0, NotSerialized)
            {
                Local0 = \_SB.HSEN.TPCK
                If (Local0 == 0xFFFFFFFF) { Return (0x0BB8) }
                Return (Local0)
            }
            Method (_PSV, 0, NotSerialized) { Return (0x1058) }
            Method (_HOT, 0, NotSerialized) { Return (0x106C) }
            Method (_CRT, 0, NotSerialized) { Return (0x1076) }
            Method (_TC1, 0, NotSerialized) { Return (0x02) }
            Method (_TC2, 0, NotSerialized) { Return (0x05) }
            Method (_TSP, 0, NotSerialized) { Return (0x0A) }
            Method (_TZP, 0, NotSerialized) { Return (0x012C) }
            Method (_AC0, 0, NotSerialized) { Return (0x0FA0) }
            Method (_PSL, 0, NotSerialized) { Return (Package (0x01) { \_SB.CPUS.C000 }) }
            Name (_AL0, Package (0x01) { FAN0 })
        }

        ThermalZone (TZ01)
        {
            Method (_TMP, 0, NotSerialized)
            {
                Local0 = \_SB.HSEN.TPCR
                If (Local0 == 0xFFFFFFFF) { Return (0x0BB8) }
                Return (Local0)
            }
            Method (_PSV, 0, NotSerialized) { Return (0x1058) }
            Method (_HOT, 0, NotSerialized) { Return (0x106C) }
            Method (_CRT, 0, NotSerialized) { Return (0x1076) }
            Method (_TC1, 0, NotSerialized) { Return (0x02) }
            Method (_TC2, 0, NotSerialized) { Return (0x05) }
            Method (_TSP, 0, NotSerialized) { Return (0x0A) }
            Method (_TZP, 0, NotSerialized) { Return (0x012C) }
            Method (_AC0, 0, NotSerialized) { Return (0x0FA0) }
            Method (_PSL, 0, NotSerialized) { Return (Package (0x01) { \_SB.CPUS.C000 }) }
            Name (_AL1, Package (0x01) { FAN1 })
        }
    }
}
