#Requires -Version 5.1

<#
.SYNOPSIS
  Measures Fortnite frame rate and timer wake-up latency over one window and logs it for before/after comparison.
.DESCRIPTION
  Runs presentmon.exe for -Duration seconds while you play a benchmark map and, in the same window, samples
  a 1.25 ms high-resolution timer's wake-up latency (the ZeroHook method). No ETL trace is recorded or
  analysed, so results are ready seconds after the window ends. Prints a summary, appends one row to
  results.csv and emits the result object. Needs admin (PresentMon ETW session). No registry, service or
  system changes.
.PARAMETER Duration
  Seconds recorded (10-600). Default 60.
.PARAMETER StartDelay
  Countdown in seconds after Enter, so you can alt-tab back into the game. Default 5.
.PARAMETER Label
  Free text stored with the result (e.g. before-timer-res).
.PARAMETER ProcessName
  Game process to wait for and to filter frames by (without .exe).
.PARAMETER OutputPath
  Folder for per-run subfolders and results.csv.
.PARAMETER PresentMonPath
  Path to presentmon.exe (Intel.PresentMon.Console). Default: presentmon on PATH.
.PARAMETER XperfPath
  Path to xperf.exe (Windows Performance Toolkit) for the per-driver DPC/ISR trace. Default: xperf on
  PATH; the DPC/ISR columns stay empty when it is missing.
.PARAMETER NoPrompt
  Skip the "press Enter" prompt (unattended or smoke runs).
.EXAMPLE
  .\fortnite-benchmark.ps1 -Label before-timer-res
.EXAMPLE
  .\fortnite-benchmark.ps1 -Label after-timer-res -Duration 120
#>
[CmdletBinding()]
param(
  [ValidateRange(10, 600)][int]$Duration = 60,
  [ValidateRange(0, 60)][int]$StartDelay = 5,
  [string]$Label,
  [string]$ProcessName = 'FortniteClient-Win64-Shipping',
  [string]$OutputPath = (Join-Path -Path $env:USERPROFILE -ChildPath 'Documents\fortnite-bench'),
  [string]$PresentMonPath,
  [string]$XperfPath,
  [switch]$NoPrompt
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Common.ps1"

function Get-FrameStat {
  <#
  .SYNOPSIS
    Frame-rate statistics from a PresentMon CSV (v1 MsBetweenPresents or v2 FrameTime column).
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param(
    [Parameter(Mandatory)][string]$Path,
    # Exe name as in the Application column; all rows when omitted.
    [string]$Application
  )
  $list = [System.Collections.Generic.List[double]]::new()
  $style = [System.Globalization.NumberStyles]::Float
  $culture = [System.Globalization.CultureInfo]::InvariantCulture
  $reader = [System.IO.StreamReader]::new($Path)
  try {
    # shortcut: plain Split(','), PresentMon writes no quoted fields; switch to TextFieldParser
    # if one ever has commas
    $cols = $reader.ReadLine().Split(',')
    $appIdx = [array]::IndexOf($cols, 'Application')
    $colIdx = [array]::IndexOf($cols, 'MsBetweenPresents')
    if ($colIdx -lt 0) { $colIdx = [array]::IndexOf($cols, 'FrameTime') }
    if ($colIdx -lt 0) { throw "No MsBetweenPresents/FrameTime column in $Path" }
    $timeIdx = [array]::IndexOf($cols, 'TimeInMs')
    $filter = $Application -and $appIdx -ge 0
    $v = 0.0
    $t = 0.0
    $t0 = [double]::NaN
    while ($null -ne ($line = $reader.ReadLine())) {
      $f = $line.Split(',')
      if ($filter -and $f[$appIdx] -ne $Application) { continue }
      # Drop the first second of capture: start-of-capture hitches (shader/level load) skew the lows.
      if ($timeIdx -ge 0 -and $f.Count -gt $timeIdx -and
        [double]::TryParse($f[$timeIdx], $style, $culture, [ref]$t)) {
        if ([double]::IsNaN($t0)) { $t0 = $t }
        if ($t - $t0 -lt 1000) { continue }
      }
      if ($f.Count -gt $colIdx -and [double]::TryParse($f[$colIdx], $style, $culture, [ref]$v) -and $v -gt 0) {
        $list.Add($v)
      }
    }
  } finally {
    $reader.Dispose()
  }
  if ($list.Count -eq 0) { return }
  $ms = $list.ToArray()
  [array]::Sort($ms)
  [array]::Reverse($ms)  # worst (largest) first
  $low = {
    param([double]$Fraction)
    $n = [math]::Max(1, [int][math]::Ceiling($ms.Count * $Fraction))
    $sum = 0.0
    for ($i = 0; $i -lt $n; $i++) { $sum += $ms[$i] }
    [math]::Round(1000 / ($sum / $n), 1)
  }
  $p99 = $ms[[math]::Max(0, [int][math]::Ceiling($ms.Count * 0.01) - 1)]
  $total = 0.0
  foreach ($x in $ms) { $total += $x }
  [pscustomobject][ordered]@{
    FrameCount = $ms.Count
    AvgFps = [math]::Round(1000 / ($total / $ms.Count), 1)
    Low1Pct = & $low 0.01
    Low01Pct = & $low 0.001
    P99FrameTimeMs = [math]::Round($p99, 2)
  }
}

$script:TimerSource = @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;

public static class FnBenchTimer {
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern IntPtr CreateWaitableTimerExW(IntPtr a, string name, uint flags, uint access);
  [DllImport("kernel32.dll")]
  static extern bool SetWaitableTimer(IntPtr t, ref long due, int period, IntPtr f, IntPtr arg, bool resume);
  [DllImport("kernel32.dll")]
  static extern uint WaitForSingleObject(IntPtr h, uint ms);
  [DllImport("kernel32.dll")]
  static extern bool CloseHandle(IntPtr h);

  // Blocks for `seconds`, sleeping on a 1.25 ms high-resolution timer; returns each wake-up's
  // overshoot in microseconds. Raised thread priority keeps the probe itself out of the numbers.
  public static double[] Sample(int seconds) {
    IntPtr timer = CreateWaitableTimerExW(IntPtr.Zero, null, 0x2, 0x1F0003);  // HIGH_RESOLUTION
    if (timer == IntPtr.Zero) throw new InvalidOperationException("High-resolution timer unavailable");
    var list = new System.Collections.Generic.List<double>(seconds * 900);
    var prev = Thread.CurrentThread.Priority;
    Thread.CurrentThread.Priority = ThreadPriority.Highest;
    try {
      double freq = Stopwatch.Frequency / 1e6;
      long end = Stopwatch.GetTimestamp() + (long)seconds * Stopwatch.Frequency;
      while (true) {
        long due = -12500;  // 1.25 ms, relative, 100 ns units
        long t0 = Stopwatch.GetTimestamp();
        if (t0 >= end) break;
        SetWaitableTimer(timer, ref due, 0, IntPtr.Zero, IntPtr.Zero, false);
        WaitForSingleObject(timer, 100);
        list.Add((Stopwatch.GetTimestamp() - t0) / freq - 1250.0);
      }
    } finally {
      Thread.CurrentThread.Priority = prev;
      CloseHandle(timer);
    }
    return list.ToArray();
  }
}
'@

function Get-TimerLatencyStat {
  <#
  .SYNOPSIS
    Timer wake-up latency stats from overshoot samples (microseconds), ZeroHook style: delays are
    measured above the median overshoot, which is the timer's own baseline.
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param([Parameter(Mandatory)][double[]]$Overshoot)
  $sorted = [double[]]$Overshoot.Clone()
  [array]::Sort($sorted)
  $n = $sorted.Count
  $baseline = $sorted[[int][math]::Floor(($n - 1) / 2)]
  $at = {
    param([double]$Fraction)
    $idx = [math]::Min($n - 1, [int][math]::Ceiling($n * $Fraction) - 1)
    [math]::Round($sorted[$idx] - $baseline, 1)
  }
  $over500 = 0
  foreach ($x in $sorted) { if ($x - $baseline -gt 500) { $over500++ } }
  [pscustomobject][ordered]@{
    Samples = $n
    BaselineUs = [math]::Round($baseline, 1)
    P99Us = & $at 0.99
    P999Us = & $at 0.999
    MaxUs = [math]::Round($sorted[$n - 1] - $baseline, 1)
    Over500Us = $over500
  }
}

function Get-DpcIsrStat {
  <#
  .SYNOPSIS
    Worst DPC and ISR duration per kind from an `xperf -a dpcisr` report, plus the module behind it.
  .DESCRIPTION
    xperf only prints power-of-two duration histograms, so the max is the upper bound of the highest
    non-empty bucket (MaxDpcUs 256 means the longest DPC took 128-256 us).
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param([Parameter(Mandatory)][string]$Path)
  $worst = @{ Dpc = @{ Us = 0; Count = 0; Module = $null }; Isr = @{ Us = 0; Count = 0; Module = $null } }
  $kind = $null
  $module = $null
  foreach ($line in [System.IO.File]::ReadLines($Path)) {
    if ($line -eq 'DPC Info') { $kind = 'Dpc'; $module = $null; continue }
    if ($line -eq 'Interrupt Info') { $kind = 'Isr'; $module = $null; continue }
    if ($line -match '^Total = \d+ for module (.+)$') { $module = $Matches[1]; continue }
    # Per-module histograms only; the all-module one ("Total = N") would hide the culprit.
    if (-not $kind -or -not $module -or $line -notmatch '<=\s*(\d+) usecs,\s*(\d+),') { continue }
    $us = [int]$Matches[1]
    $count = [int]$Matches[2]
    $w = $worst[$kind]
    if ($count -gt 0 -and ($us -gt $w.Us -or ($us -eq $w.Us -and $count -gt $w.Count))) {
      $w.Us = $us; $w.Count = $count; $w.Module = $module
    }
  }
  [pscustomobject][ordered]@{
    MaxDpcUs = $worst.Dpc.Us
    WorstDpcModule = $worst.Dpc.Module
    MaxIsrUs = $worst.Isr.Us
    WorstIsrModule = $worst.Isr.Module
  }
}


function Invoke-FortniteBenchmark {
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param(
    [int]$Duration, [int]$StartDelay, [string]$Label, [string]$ProcessName,
    [string]$OutputPath, [string]$PresentMonPath, [string]$XperfPath, [switch]$NoPrompt
  )
  if (-not $PresentMonPath) { $PresentMonPath = Resolve-Tool -Name 'presentmon' -Optional }
  if (-not $PresentMonPath -or -not (Test-Path -LiteralPath $PresentMonPath)) {
    throw 'presentmon.exe not found (winget install Intel.PresentMon.Console). Pass -PresentMonPath.'
  }

  if (-not (Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)) {
    Write-Info "Waiting for $ProcessName ..."
    while (-not (Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)) { Start-Sleep -Seconds 2 }
  }
  if (-not $NoPrompt) { $null = Read-Host 'Load the benchmark map, then press Enter' }
  for ($i = $StartDelay; $i -gt 0; $i--) { Write-Info "Recording in $i ..."; Start-Sleep -Seconds 1 }

  $stamp = Get-Date
  $name = $stamp.ToString('yyyyMMdd-HHmmss')
  if ($Label) { $name += "-$Label" }
  $run = Join-Path -Path $OutputPath -ChildPath $name
  $null = New-Item -ItemType Directory -Path $run -Force
  $csv = Join-Path -Path $run -ChildPath 'presentmon.csv'

  Write-Info "Recording $Duration s ..."
  $pmArgs = @(
    '--process_name', "$ProcessName.exe", '--output_file', "`"$csv`"", '--timed', $Duration,
    '--terminate_after_timed', '--no_console_stats', '--stop_existing_session'
  )
  if (-not ('FnBenchTimer' -as [type])) { Add-Type -TypeDefinition $script:TimerSource }
  if (-not $XperfPath) { $XperfPath = Resolve-Tool -Name 'xperf' -Optional }
  if (-not $XperfPath) { Write-Warn 'xperf.exe not found (Windows Performance Toolkit); no per-driver DPC/ISR.' }
  $etl = Join-Path -Path $run -ChildPath 'dpcisr.etl'
  $traced = $false
  if ($XperfPath) {
    # Only DPC/ISR events (+ image loads for module names): ~3 MB/s, not a full kernel trace.
    $xpOn = @(
      '-on', 'PROC_THREAD+LOADER+DPC+INTERRUPT', '-f', (Join-Path -Path $run -ChildPath 'kernel.etl'),
      '-BufferSize', '1024', '-MinBuffers', '64', '-MaxBuffers', '512'
    )
    $null = & $XperfPath @xpOn
    if ($LASTEXITCODE -ne 0) { Write-Warn "xperf -on failed ($LASTEXITCODE); is another kernel trace running?" }
    $traced = $LASTEXITCODE -eq 0
  }
  try {
    $pm = Start-Process -FilePath $PresentMonPath -ArgumentList $pmArgs -PassThru -NoNewWindow
    # The probe blocks for the same window, so all three cover the same seconds.
    $timer = Get-TimerLatencyStat -Overshoot ([FnBenchTimer]::Sample($Duration))
  } finally {
    if ($traced) { $null = & $XperfPath -d $etl }
  }
  $null = $pm.WaitForExit(30000)
  if (-not (Test-Path -LiteralPath $csv)) { throw "presentmon produced no CSV in $run" }

  $dpc = $null
  if ($traced -and (Test-Path -LiteralPath $etl)) {
    $report = Join-Path -Path $run -ChildPath 'dpcisr.txt'
    $null = & $XperfPath -i $etl -o $report -a dpcisr
    if ($LASTEXITCODE -eq 0) { $dpc = Get-DpcIsrStat -Path $report } else { Write-Warn 'xperf -a dpcisr failed.' }
    # The report keeps the per-driver histograms; the ETLs are ~3 MB per second recorded each.
    Remove-Item -LiteralPath $etl, (Join-Path -Path $run -ChildPath 'kernel.etl') -Force -ErrorAction Ignore
  }

  $fps = Get-FrameStat -Path $csv -Application "$ProcessName.exe"
  if (-not $fps) { Write-Warn "No frames captured for $ProcessName.exe (is it presenting?)." }

  $result = [pscustomobject][ordered]@{
    Timestamp = $stamp.ToString('s')
    Label = $Label
    Duration = $Duration
    AvgFps = $fps.AvgFps
    Low1Pct = $fps.Low1Pct
    Low01Pct = $fps.Low01Pct
    P99FrameTimeMs = $fps.P99FrameTimeMs
    TimerP99Us = $timer.P99Us
    TimerP999Us = $timer.P999Us
    TimerMaxUs = $timer.MaxUs
    TimerOver500Us = $timer.Over500Us
    MaxDpcUs = $dpc.MaxDpcUs
    WorstDpcModule = $dpc.WorstDpcModule
    MaxIsrUs = $dpc.MaxIsrUs
    WorstIsrModule = $dpc.WorstIsrModule
    RunFolder = $run
  }
  $log = Join-Path -Path $OutputPath -ChildPath 'results.csv'
  # Rows from older layouts (xtw, timer-only) have different columns; keep them aside.
  $header = if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -TotalCount 1 }
  if ($header -and $header -notlike '*WorstDpcModule*') {
    $old = if ($header -like '*TimerP99Us*') { 'results-timer.csv' } else { 'results-xtw.csv' }
    Move-Item -LiteralPath $log -Destination (Join-Path -Path $OutputPath -ChildPath $old) -Force
  }
  $result | Export-Csv -LiteralPath $log -Append -NoTypeInformation
  $result
}


if ($MyInvocation.InvocationName -ne '.') {
  Request-AdminElevation -BoundParameters $PSBoundParameters
  Write-Header 'Fortnite Benchmark'
  $bench = @{
    Duration = $Duration; StartDelay = $StartDelay; Label = $Label; ProcessName = $ProcessName
    OutputPath = $OutputPath; PresentMonPath = $PresentMonPath; XperfPath = $XperfPath; NoPrompt = $NoPrompt
  }
  $r = Invoke-FortniteBenchmark @bench
  $r | Format-List | Out-String | Write-Host
  $r
}
