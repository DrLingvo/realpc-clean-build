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
$RP_BENCH_VERSION = "1.1.0"   # 1.1.0: jitter over the full window via a bounded histogram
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

    // Sample QPC back-to-back for the FULL `ms` window and accumulate the gaps
    // between consecutive reads into a bounded histogram, so the measurement
    // covers the whole window (not just the first fraction of a second) while
    // using fixed memory. Percentiles are read back from the histogram.
    // Returns: [p50ns, p99ns, p9999ns, stalls>100us, maxns, count].
    public static double[] Jitter(int ms) {
        long f; QueryPerformanceFrequency(out f);
        double tpc = 1e9 / f;                          // ns per tick
        const int BUCKETNS = 100;                      // ~QPC tick resolution
        const int NB = 100000;                         // 0..10 ms in 100 ns buckets
        long[] h = new long[NB + 1];                   // last bucket = overflow (>10 ms)
        long count = 0, stalls = 0, maxns = 0;
        long start, now, prev;
        QueryPerformanceCounter(out start); prev = start; now = start;
        long budget = (long)(f * (double)ms / 1000.0);
        while (now - start < budget) {
            QueryPerformanceCounter(out now);
            long dns = (long)((now - prev) * tpc); prev = now;
            count++;
            if (dns > maxns) maxns = dns;
            if (dns > 100000) stalls++;
            int b = (int)(dns / BUCKETNS);
            if (b < 0) b = 0; if (b > NB) b = NB;
            h[b]++;
        }
        double[] pct = { 50, 99, 99.99 };
        long[] target = new long[3];
        for (int i = 0; i < 3; i++) target[i] = (long)Math.Ceiling(pct[i] / 100.0 * count);
        double[] outp = new double[6];
        int pi = 0; long cum = 0;
        for (int b = 0; b <= NB && pi < 3; b++) {
            cum += h[b];
            while (pi < 3 && cum >= target[pi]) { outp[pi] = (double)b * BUCKETNS; pi++; }
        }
        outp[3] = stalls; outp[4] = maxns; outp[5] = count;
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

Write-Host "sampling jitter for $Seconds s (full window)..."
$j = [RealpcBench]::Jitter($Seconds * 1000)
$p50    = $j[0] / 1000.0   # ns -> us
$p99    = $j[1] / 1000.0
$p9999  = $j[2] / 1000.0
$stalls = [long]$j[3]
$maxus  = $j[4] / 1000.0
$count  = [long]$j[5]

function Row($name, $value, $unit, $ok) {
    $mark = if ($ok) { "[ ok ]" } else { "[FAIL]" }
    $color = if ($ok) { "Green" } else { "Red" }
    Write-Host ("  {0}  {1,-18} {2,10:N2} {3}" -f $mark, $name, $value, $unit) -ForegroundColor $color
}

Write-Host ""
Write-Host "results ($count samples over $Seconds s):"
Row "QPC cost"        $qpcNs   "ns" ($qpcNs   -lt $QpcMaxNs)
Row "jitter p50"      $p50     "us" $true
Row "jitter p99"      $p99     "us" $true
Row "jitter p99.99"   $p9999   "us" ($p9999   -lt $JitterMaxUs)
Row "jitter max"      $maxus   "us" $true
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
