# realpc-timing-bench.ps1 - measure the timing tells that CPU pinning can move.
#
# Run this INSIDE the Windows guest (an RDP session is fine), before and after
# applying realpc-pin, to see whether the scheduling jitter tail and the cost of
# reading the clock actually improved - instead of judging by feel.
#
# It measures the two signals that matter most for "timing anomaly" detectors:
#   * QPC cost     - ns per QueryPerformanceCounter call. On bare metal ~15 ns;
#                    a mis-scheduled VM can show hundreds to >1000 ns.
#   * jitter tail  - p99.99 of the gap between back-to-back clock reads, plus the
#                    count of stalls over 100 us. This is what shows up as hitching.
# It does NOT measure per-CPUID VM-exit latency: on Intel that is an architectural
# wall pinning cannot move (see DETECTION-MATRIX).
#
# Usage (in the guest, PowerShell):
#   powershell -ExecutionPolicy Bypass -File realpc-timing-bench.ps1
#   powershell -ExecutionPolicy Bypass -File realpc-timing-bench.ps1 -Seconds 20

############################### CONFIG ########################################
param(
    [int]$Seconds       = 10,     # jitter sampling window
    [long]$QpcIters     = 2000000,# QPC-cost loop iterations
    [double]$QpcMaxNs   = 50,     # pass threshold: QPC cost (ns)
    [double]$JitterMaxUs= 20,     # pass threshold: jitter p99.99 (us)
    [int]$StallMax      = 20      # pass threshold: count of stalls > 100 us
)
$RP_BENCH_VERSION = "1.0.0"
############################# /CONFIG #########################################

Write-Host "realpc-timing-bench $RP_BENCH_VERSION" -ForegroundColor Cyan

# A small compiled helper: tight loops in C# so the measurement is not dominated
# by PowerShell's own per-iteration overhead.
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class RealpcBench {
    [DllImport("kernel32.dll")] static extern bool QueryPerformanceCounter(out long c);
    [DllImport("kernel32.dll")] static extern bool QueryPerformanceFrequency(out long f);

    public static double Freq() { long f; QueryPerformanceFrequency(out f); return (double)f; }

    // Average ns per QueryPerformanceCounter call over `iters` calls.
    public static double QpcCostNs(long iters) {
        long f; QueryPerformanceFrequency(out f);
        long a, b; QueryPerformanceCounter(out a);
        long sink = 0, c;
        for (long i = 0; i < iters; i++) { QueryPerformanceCounter(out c); sink += c; }
        QueryPerformanceCounter(out b);
        if (sink == -1) Console.Write("");            // keep the loop from being optimized away
        return (double)(b - a) * 1e9 / f / iters;
    }

    // Sample QPC back-to-back for `ms` milliseconds; return the gap between
    // consecutive reads, in nanoseconds. The tail of this distribution is jitter.
    public static long[] Gaps(int ms) {
        long f; QueryPerformanceFrequency(out f);
        double tpc = 1e9 / f;                          // ns per tick
        long start, now, prev;
        QueryPerformanceCounter(out start); prev = start; now = start;
        // 10M samples (~80 MB) is ample for a p99.99 and bounds memory; stop at
        // whichever comes first, the time budget or a full buffer.
        var buf = new long[10000000];
        int n = 0;
        long budget = (long)(f * ms / 1000.0);
        while (n < buf.Length && now - start < budget) {
            QueryPerformanceCounter(out now);
            long d = now - prev; prev = now;
            buf[n++] = (long)(d * tpc);
        }
        var outp = new long[n];
        Array.Copy(buf, outp, n);
        return outp;
    }
}
"@

$cpu = (Get-CimInstance Win32_Processor | Select-Object -First 1)
Write-Host ("host CPU: {0}  ({1} cores / {2} logical)" -f $cpu.Name.Trim(), $cpu.NumberOfCores, $cpu.NumberOfLogicalProcessors)
Write-Host ("QPC frequency: {0:N0} Hz" -f [RealpcBench]::Freq())
Write-Host ""

Write-Host "measuring QPC cost ($QpcIters calls)..."
$qpcNs = [RealpcBench]::QpcCostNs($QpcIters)

Write-Host "sampling jitter for $Seconds s..."
$gaps = [RealpcBench]::Gaps($Seconds * 1000)
$sorted = [long[]]$gaps; [Array]::Sort($sorted)
function Pct($arr, [double]$p) {
    if ($arr.Length -eq 0) { return 0 }
    $i = [int][Math]::Floor($p / 100.0 * ($arr.Length - 1))
    return $arr[$i]
}
$p50   = (Pct $sorted 50)   / 1000.0   # ns -> us
$p99   = (Pct $sorted 99)   / 1000.0
$p9999 = (Pct $sorted 99.99)/ 1000.0
$stalls = ($gaps | Where-Object { $_ -gt 100000 }).Count   # gaps > 100 us

function Row($name, $value, $unit, $ok) {
    $mark = if ($ok) { "[ ok ]" } else { "[FAIL]" }
    $color = if ($ok) { "Green" } else { "Red" }
    Write-Host ("  {0}  {1,-18} {2,10:N2} {3}" -f $mark, $name, $value, $unit) -ForegroundColor $color
}

Write-Host ""
Write-Host "results ($($gaps.Length) samples):"
Row "QPC cost"        $qpcNs   "ns" ($qpcNs   -lt $QpcMaxNs)
Row "jitter p50"      $p50     "us" $true
Row "jitter p99"      $p99     "us" $true
Row "jitter p99.99"   $p9999   "us" ($p9999   -lt $JitterMaxUs)
Row "stalls > 100us"  $stalls  ""   ($stalls  -lt $StallMax)

$pass = ($qpcNs -lt $QpcMaxNs) -and ($p9999 -lt $JitterMaxUs) -and ($stalls -lt $StallMax)
Write-Host ""
if ($pass) {
    Write-Host "PASS - QPC cost and the jitter tail are in the bare-metal range." -ForegroundColor Green
} else {
    Write-Host "Out of range. If you just applied pinning, reboot the guest and re-run" -ForegroundColor Yellow
    Write-Host "(Windows calibrates the TSC at boot). Check the host governor is" -ForegroundColor Yellow
    Write-Host "'performance' and that realpc-pin put the emulator off the vCPU cores." -ForegroundColor Yellow
}
Write-Host ""
Write-Host "Reference (well-tuned guest): QPC ~15 ns, jitter p99.99 ~3 us, stalls 0-2." -ForegroundColor DarkGray
