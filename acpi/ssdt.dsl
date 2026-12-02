/*
 * RealPC thermal SSDT  (merged)
 * Version: 1.1.0
 *
 * Change vs 1.0 (the current /root/realpc/ssdt.aml):
 *   - FAN0/FAN1 are now OS-ACTUATABLE: each gets a PowerResource (FN00/FN01)
 *     with _STA/_ON/_OFF and a _PR0 that references it. This is the missing
 *     piece vs the real Dell (SSDT4 "Ther_Rvp"), whose fans are backed by
 *     PowerResources. An actuatable active-cooling path is what makes the
 *     Power Manager register the zone and populate
 *     Win32_PerfFormattedData_Counters_ThermalZoneInformation (al-khaser's
 *     perfctrs_thermalzoneinfo_wmi(); count==0 => VM).
 *   - Passive methods parked X-prefixed (XPSV/XPSL/XTC1/XTC2/XTSP), exactly
 *     as the Dell does. The old live _PSV/_PSL pointed at \_SB.CPUS.C000, a
 *     QEMU CPU with no throttling controls - not actuatable, so it never
 *     helped. Active cooling alone is sufficient on the real Dell.
 *   - Fixed TZ01: its active list is now _AL0 (was _AL1, which left _AC0
 *     with no matching list).
 *   - _TMP still reads the real host sensor via \_SB.HSEN (unchanged).
 *   - \_SB (HSEN + PNP stub devices) kept verbatim.
 *   - OEM Revision bumped 1 -> 2 to mark the table change.
 */
DefinitionBlock ("", "SSDT", 2, "DELL  ", "CBX3    ", 0x00000002)
{
    Scope (\_SB)
    {
        Device (HSEN)
        {
            Name (_HID, EisaId ("PNP0C02") /* PNP Motherboard Resources */)
            Name (_UID, "HWMON")
            Name (_STA, 0x0F)
            Name (_CRS, ResourceTemplate ()
            {
                IO (Decode16,
                    0x0610,             // Range Minimum
                    0x0610,             // Range Maximum
                    0x01,               // Alignment
                    0x20,               // Length
                    )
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

        Device (RPIC)
        {
            Name (_HID, "PNP0000" /* 8259-compatible PIC */)
            Name (_STA, Zero)
        }

        Device (RPWB)
        {
            Name (_HID, "PNP0C0C" /* Power Button Device */)
            Name (_STA, Zero)
        }

        Device (RSLB)
        {
            Name (_HID, "PNP0C0E" /* Sleep Button Device */)
            Name (_STA, Zero)
        }

        Device (RWMI)
        {
            Name (_HID, "PNP0C14" /* WMI Device */)
            Name (_STA, Zero)
        }

        Device (RPMC)
        {
            Name (_HID, "PNP0D80" /* System Power Management Controller */)
            Name (_STA, Zero)
        }
    }

    Scope (\_TZ)
    {
        /* OS-actuatable power resources backing the fans (mirrors Dell FNxx) */
        PowerResource (FN00, 0x00, 0x0000)
        {
            Name (FST0, Zero)
            Method (_STA, 0, Serialized) { Return (FST0) }
            Method (_ON,  0, Serialized) { FST0 = One }
            Method (_OFF, 0, Serialized) { FST0 = Zero }
        }

        PowerResource (FN01, 0x00, 0x0000)
        {
            Name (FST1, Zero)
            Method (_STA, 0, Serialized) { Return (FST1) }
            Method (_ON,  0, Serialized) { FST1 = One }
            Method (_OFF, 0, Serialized) { FST1 = Zero }
        }

        Device (FAN0)
        {
            Name (_HID, EisaId ("PNP0C0B") /* Fan (Thermal Solution) */)
            Name (_UID, "CPU-FAN")
            Name (_PR0, Package (0x01) { FN00 })          // <-- now OS-actuatable
            Name (_FIF, Package (0x04) { Zero, 0x32, 0x02, Zero })
            Method (_FST, 0, NotSerialized)
            {
                Local0 = \_SB.HSEN.FAN0
                If ((Local0 == 0xFFFFFFFF)) { Local0 = Zero }
                Local1 = Package (0x03) { Zero, 0x32, Zero }
                Local1 [0x02] = Local0
                Return (Local1)
            }
        }

        Device (FAN1)
        {
            Name (_HID, EisaId ("PNP0C0B") /* Fan (Thermal Solution) */)
            Name (_UID, "SYS-FAN")
            Name (_PR0, Package (0x01) { FN01 })          // <-- now OS-actuatable
            Name (_FIF, Package (0x04) { Zero, 0x32, 0x02, Zero })
            Method (_FST, 0, NotSerialized)
            {
                Local0 = \_SB.HSEN.FAN1
                If ((Local0 == 0xFFFFFFFF)) { Local0 = Zero }
                Local1 = Package (0x03) { Zero, 0x32, Zero }
                Local1 [0x02] = Local0
                Return (Local1)
            }
        }

        ThermalZone (TZ00)
        {
            Method (_SCP, 1, Serialized) { }              // set cooling policy (no-op)

            Method (_TMP, 0, NotSerialized)               // real sensor
            {
                Local0 = \_SB.HSEN.TPCK
                If ((Local0 == 0xFFFFFFFF)) { Return (0x0BB8) }
                Return (Local0)
            }

            Method (_CRT, 0, NotSerialized) { Return (0x1076) }   // critical
            Method (_AC0, 0, NotSerialized) { Return (0x0FA0) }   // active trip 0
            Name   (_AL0, Package (0x01) { FAN0 })                // active list 0

            /* passive parked (dormant), mirrors Dell X-prefix */
            Method (XPSV, 0, NotSerialized) { Return (0x1058) }
            Name   (XPSL, Package (0x00) { })
            Method (XTC1, 0, NotSerialized) { Return (0x02) }
            Method (XTC2, 0, NotSerialized) { Return (0x05) }
            Method (XTSP, 0, NotSerialized) { Return (0x0A) }
        }

        ThermalZone (TZ01)
        {
            Method (_SCP, 1, Serialized) { }

            Method (_TMP, 0, NotSerialized)
            {
                Local0 = \_SB.HSEN.TPCR
                If ((Local0 == 0xFFFFFFFF)) { Return (0x0BB8) }
                Return (Local0)
            }

            Method (_CRT, 0, NotSerialized) { Return (0x1076) }
            Method (_AC0, 0, NotSerialized) { Return (0x0FA0) }
            Name   (_AL0, Package (0x01) { FAN1 })                // fixed: _AL0 (was _AL1)

            Method (XPSV, 0, NotSerialized) { Return (0x1058) }
            Name   (XPSL, Package (0x00) { })
            Method (XTC1, 0, NotSerialized) { Return (0x02) }
            Method (XTC2, 0, NotSerialized) { Return (0x05) }
            Method (XTSP, 0, NotSerialized) { Return (0x0A) }
        }
    }
}
