#Requires -Version 5.1

BeforeAll {
  Import-Module Pester -MinimumVersion 5.0
  # Dot-sourcing loads the functions without running the benchmark (InvocationName guard).
  . "$PSScriptRoot/../Scripts/fortnite-benchmark.ps1"
  $script:fixtures = Join-Path -Path $PSScriptRoot -ChildPath 'fixtures'
}

Describe 'Get-FrameStat' {
  It 'computes fps stats from a real PresentMon CSV' {
    $r = Get-FrameStat -Path (Join-Path $script:fixtures 'presentmon.csv') -Application 'FortniteClient-Win64-Shipping.exe'
    # Fixture spans 832.6-1935.3 ms; the first second is dropped as warm-up.
    $t0 = 832.5733
    $expected = @(Import-Csv -Path (Join-Path $script:fixtures 'presentmon.csv') |
        Where-Object { [double]$_.TimeInMs - $t0 -ge 1000 }).Count
    $expected | Should -BeGreaterThan 0
    $r.FrameCount | Should -Be $expected
    $r.AvgFps | Should -BeGreaterThan 10
    $r.Low1Pct | Should -BeLessOrEqual $r.AvgFps
    $r.Low01Pct | Should -BeLessOrEqual $r.Low1Pct
    $r.P99FrameTimeMs | Should -BeGreaterThan 0
  }

  It 'returns nothing when the application has no frames' {
    Get-FrameStat -Path (Join-Path $script:fixtures 'presentmon.csv') -Application 'nope.exe' | Should -BeNullOrEmpty
  }

  It 'excludes frames in the first second of capture when TimeInMs exists' {
    $csv = Join-Path $TestDrive 'warmup.csv'
    "Application,TimeInMs,MsBetweenPresents`na.exe,5000,50`na.exe,5500,10`na.exe,6000,10`na.exe,6100,10" |
      Set-Content $csv
    $r = Get-FrameStat -Path $csv
    $r.FrameCount | Should -Be 2
    $r.P99FrameTimeMs | Should -Be 10
  }

  It 'reads the v2 FrameTime column and gives exact lows' {
    $csv = Join-Path $TestDrive 'v2.csv'
    "Application,FrameTime`na.exe,10`na.exe,10`na.exe,20`na.exe,10" | Set-Content $csv
    $r = Get-FrameStat -Path $csv
    $r.AvgFps | Should -Be 80
    $r.Low1Pct | Should -Be 50
    $r.P99FrameTimeMs | Should -Be 20
  }
}

Describe 'Get-TimerLatencyStat' {
  It 'measures delays above the median overshoot' {
    # 1000 samples at 270 us overshoot, plus 5 spikes: 1270, 770, 370, 300, 270 + 2000.
    $samples = [double[]](@(270.0) * 995 + @(1270.0, 770.0, 370.0, 300.0, 2270.0))
    $r = Get-TimerLatencyStat -Overshoot $samples
    $r.Samples | Should -Be 1000
    $r.BaselineUs | Should -Be 270
    $r.MaxUs | Should -Be 2000
    $r.Over500Us | Should -Be 2
    $r.P99Us | Should -Be 0
    $r.P999Us | Should -Be 1000
  }
}

Describe 'Get-DpcIsrStat' {
  It 'finds the worst DPC and ISR bucket and module in a real xperf dpcisr report' {
    $r = Get-DpcIsrStat -Path (Join-Path $script:fixtures 'dpcisr.txt')
    $r.MaxDpcUs | Should -Be 1024
    $r.WorstDpcModule | Should -Be 'Wdf01000.sys'
    $r.MaxIsrUs | Should -Be 128
    $r.WorstIsrModule | Should -Be 'dxgkrnl.sys'
  }

  It 'breaks a bucket tie by count and ignores the all-module histogram' {
    $txt = Join-Path $TestDrive 'tie.txt'
    @(
      'DPC Info', 'Total = 9',
      'Elapsed Time, >      512 usecs AND <=     1024 usecs,      9, or 100.00%',
      'Total = 1 for module a.sys',
      'Elapsed Time, >      128 usecs AND <=      256 usecs,      1, or 100.00%',
      'Total = 5 for module b.sys',
      'Elapsed Time, >      128 usecs AND <=      256 usecs,      5, or 100.00%',
      'Elapsed Time, >      256 usecs AND <=      512 usecs,      0, or   0.00%'
    ) | Set-Content $txt
    $r = Get-DpcIsrStat -Path $txt
    $r.MaxDpcUs | Should -Be 256
    $r.WorstDpcModule | Should -Be 'b.sys'
    $r.MaxIsrUs | Should -Be 0
  }
}

Describe 'FnBenchTimer' {
  It 'samples a 1.25 ms timer for the requested seconds' {
    Add-Type -TypeDefinition $script:TimerSource
    $s = [FnBenchTimer]::Sample(1)
    $s.Count | Should -BeGreaterThan 300
    $s.Count | Should -BeLessOrEqual 900
  }
}
