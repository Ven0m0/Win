#Requires -Version 5.1
#Requires -RunAsAdministrator
# This script enables global timer resolution and sets up a scheduled task to persist the timer resolution on logon.
# The task runs this same script with -Hold: a PowerShell loop keeps the resolution requested (no extra binary).
[CmdletBinding()]
param(
    # Internal: used by the scheduled task to hold -Resolution for the whole session.
    [switch]$Hold,
    # Internal: resolution to hold, in 100ns units (only read with -Hold).
    [ValidateRange(5000, 156250)]
    [uint32]$Resolution = 5040  # fallback default (0.504ms); overridden by Select-OptimalResolution at runtime
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Configuration
$TaskName = "SetTimerResolution-AutoStart"
$ResolutionMinHns = 5000  # 0.5ms in 100ns units
$ResolutionMaxHns = 5980  # 0.598ms cap — strictly under 0.6ms
$BenchmarkSamples = 20    # samples per resolution value

# P/Invoke bindings for NtDll timer resolution API
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class NtTimer {
    [DllImport("ntdll.dll")]
    public static extern int NtSetTimerResolution(uint DesiredResolution, bool SetResolution, out uint CurrentResolution);
    [DllImport("ntdll.dll")]
    public static extern int NtQueryTimerResolution(out uint MinimumResolution, out uint MaximumResolution, out uint CurrentResolution);
}
'@

# Hold mode (run by the scheduled task). The request lives only as long as this process, hence the loop.
if ($Hold) {
    $cur = [uint32]0
    # Stopping the task kills the conhost wrapper, not this process; exit when the parent is gone.
    $parentId = (Get-CimInstance -ClassName Win32_Process -Filter "ProcessId=$PID").ParentProcessId
    while ($true) {
        $null = [NtTimer]::NtSetTimerResolution($Resolution, $true, [ref]$cur)  # re-asserted hourly
        foreach ($tick in 1..120) {
            Start-Sleep -Seconds 30
            if (-not (Get-Process -Id $parentId -ErrorAction SilentlyContinue)) { return }
        }
    }
}

# Import shared helpers (after the hold block so the task's long-lived process stays minimal)
. "$PSScriptRoot\Common.ps1"

function Write-StatusMessage {
    [CmdletBinding()]
    param(
        [string]$Message,
        [string]$Status = "Info"  # Info, Success, Warning, Error
    )
    $colors = @{
        "Info"    = [System.ConsoleColor]'White'
        "Success" = [System.ConsoleColor]'Green'
        "Warning" = [System.ConsoleColor]'Yellow'
        "Error"   = [System.ConsoleColor]'Red'
    }
    $prefix = @{
        "Info"    = "[INFO]"
        "Success" = "[OK]"
        "Warning" = "[WARN]"
        "Error"   = "[ERROR]"
    }
    Write-ColorOutput "$($prefix[$Status]) $Message" -ForegroundColor $colors[$Status]
}

# Measures sleep accuracy for a given timer resolution (in 100ns units) using P/Invoke + stopwatch.
# Returns a PSCustomObject with Resolution, MeanMs, StdDevMs, and Score (lower = better).
function Measure-TimerResolutionAccuracy {
    param(
        [uint32]$Resolution,
        [int]$Samples = $BenchmarkSamples
    )

    $current = [uint32]0
    $null = [NtTimer]::NtSetTimerResolution($Resolution, $true, [ref]$current)
    Start-Sleep -Milliseconds 15  # allow resolution to stabilize

    $measurements = [System.Collections.Generic.List[double]]::new()
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    for ($i = 0; $i -lt $Samples; $i++) {
        $sw.Restart()
        [System.Threading.Thread]::Sleep(1)
        $sw.Stop()
        $measurements.Add($sw.Elapsed.TotalMilliseconds)
    }

    $null = [NtTimer]::NtSetTimerResolution($Resolution, $false, [ref]$current)

    $mean = ($measurements | Measure-Object -Average).Average
    $variance = ($measurements | ForEach-Object { [Math]::Pow($_ - $mean, 2) } | Measure-Object -Average).Average
    $stdDev = [Math]::Sqrt($variance)
    $score = [Math]::Abs($mean - 1.0) + $stdDev

    return [PSCustomObject]@{
        Resolution   = $Resolution
        ResolutionMs = [Math]::Round($Resolution / 10000.0, 4)
        MeanMs       = [Math]::Round($mean, 4)
        StdDevMs     = [Math]::Round($stdDev, 4)
        Score        = [Math]::Round($score, 6)
    }
}

# Tests all resolution values in [$MinHns..$MaxHns] with $Step increments and returns
# the uint32 value with the lowest sleep-accuracy score.
function Select-OptimalResolution {
    param(
        [uint32]$MinHns = $ResolutionMinHns,
        [uint32]$MaxHns = $ResolutionMaxHns,
        [uint32]$Step = 20  # 0.002ms granularity
    )
    # Another holder at a finer resolution makes every candidate measure the same, so the sweep is noise.
    [uint32]$coarsest = 0; [uint32]$finest = 0; [uint32]$active = 0
    $null = [NtTimer]::NtQueryTimerResolution([ref]$coarsest, [ref]$finest, [ref]$active)
    if ($active -gt 0 -and $active -lt $MinHns) {
        throw ("Another process already holds {0}ms (finer than {1}ms). Stop it (e.g. the " -f
            ($active / 10000.0), ($MinHns / 10000.0)) +
            "'timer-resolution-utility-holder' task) and re-run to benchmark."
    }

    $count = [Math]::Floor(($MaxHns - $MinHns) / $Step) + 1
    Write-StatusMessage "Measuring $count resolution values ($($MinHns/10000.0)ms - $($MaxHns/10000.0)ms, step 0.002ms)..." "Info"

    $results = [System.Collections.Generic.List[object]]::new()
    $value = $MinHns
    while ($value -le $MaxHns) {
        $r = Measure-TimerResolutionAccuracy -Resolution $value
        Write-StatusMessage ("  {0,6} ({1}ms)  mean={2}ms  stddev={3}ms  score={4}" -f `
                $r.Resolution, $r.ResolutionMs, $r.MeanMs, $r.StdDevMs, $r.Score) "Info"
        $results.Add($r)
        $value += $Step
    }

    $best = $results | Sort-Object Score | Select-Object -First 1
    Write-StatusMessage ("Optimal resolution: {0} ({1}ms)  mean={2}ms  stddev={3}ms" -f `
            $best.Resolution, $best.ResolutionMs, $best.MeanMs, $best.StdDevMs) "Success"
    return [uint32]$best.Resolution
}

function Set-TimerResolutionTask {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param([switch]$Force = $false)

    Write-StatusMessage "Checking for scheduled task '$TaskName'..." "Info"
    $existingTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue

    if ($existingTask -and -not $Force) {
        Write-StatusMessage "Scheduled task '$TaskName' already exists, skipping creation" "Success"
        return $true
    }

    if ($existingTask -and $Force) {
        Write-StatusMessage "Removing existing task for reconfiguration..." "Info"
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    }

    Write-StatusMessage "Creating scheduled task '$TaskName'..." "Info"

    try {
        $holdArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Hold -Resolution $Resolution"
        # conhost --headless: no window and no console tab, whatever the default terminal is
        $action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\conhost.exe" `
            -Argument "--headless powershell.exe $holdArgs"
        $trigger = New-ScheduledTaskTrigger -AtLogOn
        $settings = New-ScheduledTaskSettingsSet `
            -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
        $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
        $null = Register-ScheduledTask -TaskName $TaskName -Action $action `
            -Trigger $trigger -Settings $settings -Principal $principal -Force -ErrorAction Stop

        Write-StatusMessage "Scheduled task '$TaskName' created successfully" "Success"
        Write-StatusMessage "Task will run at: At Logon" "Info"
        Write-StatusMessage ("Timer resolution: {0}ms ({1} * 100ns)" -f ($Resolution / 10000.0), $Resolution) "Info"
        Write-StatusMessage "Holder script: $PSCommandPath" "Info"
        return $true
    }
    catch {
        Write-StatusMessage "Failed to create scheduled task: $($_.Exception.Message)" "Error"
        return $false
    }
}

function Start-TimerResolutionNow {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param()
    Write-StatusMessage "Starting timer resolution now..." "Info"

    try {
        $taskInfo = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
        if ($taskInfo.State -eq "Running") {
            Write-StatusMessage "Task is already running" "Success"
            return $true
        }
        Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop
        Start-Sleep -Seconds 1
        $taskInfo = Get-ScheduledTask -TaskName $TaskName
        if ($taskInfo.State -eq "Running") {
            Write-StatusMessage "Task started via Task Scheduler (State: Running)" "Success"
            return $true
        }
    }
    catch {
        Write-StatusMessage "Could not start via Task Scheduler, trying direct execution..." "Warning"
    }

    try {
        $process = Start-Process -FilePath powershell.exe -WindowStyle Hidden -PassThru -ArgumentList (
            "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Hold -Resolution $Resolution")
        Write-StatusMessage "Holder started directly (PID: $($process.Id))" "Success"
        return $true
    }
    catch {
        Write-StatusMessage "Failed to start the holder: $($_.Exception.Message)" "Error"
        return $false
    }
}

function Get-OSBuild {
    [Environment]::OSVersion.Version.Build
}

function Set-GlobalTimerResolutionKey {
    # PC-Tuning: only Win11 / Server 2022+ (build 22000+) reads this key; the Win10 kernel ignores it.
    # The SetTimerResolution task still works on Win10 (per-process requests), so only the key is skipped.
    if ((Get-OSBuild) -lt 22000) {
        Write-StatusMessage ("GlobalTimerResolutionRequests is ignored before Windows 11 (build 22000); " +
            "skipping the registry write.") "Info"
        return
    }
    New-RestorePoint -Description 'Before global timer resolution registry change'
    Set-RegistryValue `
        -Path 'HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\kernel' `
        -Name 'GlobalTimerResolutionRequests' -Type REG_DWORD -Data '1'
    Write-StatusMessage "Registry configured (GlobalTimerResolutionRequests = 1)" "Success"
}

function Get-TimerResolutionStatus {
    Write-StatusMessage "" "Info"
    Write-StatusMessage "=== Timer Resolution Status ===" "Info"

    try {
        $globalEnabled = (Get-ItemProperty `
                -Path "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\kernel" `
                -Name "GlobalTimerResolutionRequests" `
                -ErrorAction SilentlyContinue).GlobalTimerResolutionRequests
        if ($globalEnabled -eq 1) {
            Write-StatusMessage "Global Timer Resolution: ENABLED" "Success"
        }
        else {
            Write-StatusMessage "Global Timer Resolution: Not set or disabled" "Warning"
        }
    }
    catch {
        Write-StatusMessage "Global Timer Resolution: Unable to check registry" "Warning"
    }

    [uint32]$coarsest = 0; [uint32]$finest = 0; [uint32]$active = 0
    $null = [NtTimer]::NtQueryTimerResolution([ref]$coarsest, [ref]$finest, [ref]$active)
    Write-StatusMessage ("Current system timer resolution: {0}ms" -f ($active / 10000.0)) "Info"

    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($task) {
        Write-StatusMessage "Scheduled task: EXISTS (State: $($task.State))" "Success"
    }
    else {
        Write-StatusMessage "Scheduled task: NOT FOUND" "Warning"
    }
}

# ==================== MAIN EXECUTION ====================

# Skip main when dot-sourced (e.g. by Pester tests) — the steps below write
# registry, register a scheduled task, and 'exit 1' would kill the host process.
if ($MyInvocation.InvocationName -eq '.') { return }

$isAdmin = Test-IsAdmin
if (-not $isAdmin) {
    Write-StatusMessage "This script requires Administrator privileges. Please run as administrator." "Error"
    exit 1
}

Write-StatusMessage "=== Enabling Global Timer Resolution for Windows ===" "Info"
Write-StatusMessage "" "Info"

# Step 1: Select optimal timer resolution by measuring sleep accuracy
Write-StatusMessage "Step 1: Selecting optimal timer resolution (0.5ms - 0.598ms, 0.002ms steps)..." "Info"
try {
    $Resolution = Select-OptimalResolution
}
catch {
    Write-StatusMessage "Resolution measurement failed: $($_.Exception.Message). Using default $Resolution." "Warning"
}
Write-StatusMessage "" "Info"

# Step 2: Enable registry key for global timer resolution
Write-StatusMessage "Step 2: Configuring registry for global timer resolution..." "Info"
try {
    Set-GlobalTimerResolutionKey
}
catch {
    Write-StatusMessage "Failed to configure registry: $($_.Exception.Message)" "Error"
}

# Step 3: Setup scheduled task (runs this script with -Hold)
Write-StatusMessage "" "Info"
Write-StatusMessage "Step 3: Setting up scheduled task for autostart..." "Info"
if (-not (Set-TimerResolutionTask -Force)) {
    exit 1
}

# Step 4: Start timer resolution now
Write-StatusMessage "" "Info"
Write-StatusMessage "Step 4: Starting timer resolution now..." "Info"
Start-TimerResolutionNow | Out-Null

# Step 5: Check status
Get-TimerResolutionStatus

Write-StatusMessage "" "Info"
Write-StatusMessage ("Setup complete! Timer resolution ({0}ms / {1} * 100ns) will be applied at every logon." -f ($Resolution / 10000.0), $Resolution) "Success"
Write-StatusMessage "Holder script (keep it at this path): $PSCommandPath" "Info"
