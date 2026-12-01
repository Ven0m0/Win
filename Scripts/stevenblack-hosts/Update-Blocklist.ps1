#Requires -Version 5.1
<#
.SYNOPSIS
  Refreshes the Windows hosts file from the StevenBlack unified hosts list.

.DESCRIPTION
  Downloads the consolidated hosts file published by
  https://github.com/StevenBlack/hosts, merges the locally preserved entries in
  custom-hosts.txt, and replaces the Windows hosts file.

  The previous hosts file is copied to .\backups before it is replaced, and a
  run log is appended to .\logs\update.log. The staged download is validated
  before it is merged so a failed or empty download never wipes the hosts file.

.PARAMETER InstallDir
  Folder holding this script, updateHostsWindows.ps1, custom-hosts.txt, backups
  and logs. Defaults to the folder that contains this script.

.PARAMETER MaxBackups
  How many timestamped hosts backups to keep. Older backups are removed.

.EXAMPLE
  .\Update-Blocklist.ps1 -Verbose

.OUTPUTS
  None. Writes the hosts file, backups and logs.
#>
[CmdletBinding()]
param(
  [string]$InstallDir,
  [ValidateRange(1, 100)][int]$MaxBackups = 10
)

$ErrorActionPreference = 'Stop'
if (-not $InstallDir) {
  $InstallDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}

$hostsPath = Join-Path $env:WinDir 'System32\drivers\etc\hosts'
$updater = Join-Path $InstallDir 'updateHostsWindows.ps1'
$customPath = Join-Path $InstallDir 'custom-hosts.txt'
$backupDir = Join-Path $InstallDir 'backups'
$logDir = Join-Path $InstallDir 'logs'
$logFile = Join-Path $logDir 'update.log'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$staging = Join-Path $env:TEMP ("stevenblack-hosts-$stamp.txt")

foreach ($dir in @($backupDir, $logDir)) {
  if (-not (Test-Path $dir)) {
    $null = New-Item -ItemType Directory -Path $dir -Force
  }
}

# Runs as SYSTEM under the scheduled task, so no elevation prompt is involved.
$identity = New-Object Security.Principal.WindowsPrincipal(
  [Security.Principal.WindowsIdentity]::GetCurrent()
)
if (-not $identity.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  throw 'Update-Blocklist.ps1 must run elevated (it replaces the system hosts file).'
}

function Write-Log {
  param(
    [Parameter(Mandatory)][string]$Message,
    [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
  )
  $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
  Add-Content -Path $logFile -Value $line
  Write-Verbose $line
}

if (-not (Test-Path $updater)) {
  throw "Missing upstream updater: $updater"
}

Write-Log "starting hosts refresh (staging $staging)"

try {
  # The upstream script calls exit internally, so it must run in its own process.
  $pwsh = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  $arguments = @(
    '-NoProfile', '-ExecutionPolicy', 'Bypass',
    '-File', ('"{0}"' -f $updater),
    '-OutFile', ('"{0}"' -f $staging),
    '-NoBackup'
  )
  $proc = Start-Process -FilePath $pwsh -ArgumentList $arguments -Wait -PassThru -WindowStyle Hidden
  if ($proc.ExitCode -ne 0) {
    throw "Updater exit code $($proc.ExitCode) (5/6 network, 7 cannot write output)"
  }
  if (-not (Test-Path $staging)) {
    throw 'Updater reported success but produced no output file.'
  }

  $blocklist = [System.IO.File]::ReadAllLines($staging)
  if ($blocklist.Count -gt 0) {
    $blocklist[0] = $blocklist[0].TrimStart([char]0xFEFF)
  }
  $blocked = @($blocklist | Where-Object { $_ -match '^\s*(0\.0\.0\.0|127\.0\.0\.1)\s+\S' })
  if ($blocked.Count -lt 10000) {
    throw "Refusing to install: staged list has only $($blocked.Count) entries."
  }
  Write-Log "staged list validated: $($blocklist.Count) lines, $($blocked.Count) blocked domains"

  $custom = @()
  if (Test-Path $customPath) {
    $custom = [System.IO.File]::ReadAllLines($customPath)
  }
  $customMappings = @($custom | Where-Object { $_ -match '^\s*(0\.0\.0\.0|127\.0\.0\.1|::1)\s+\S' })
  Write-Log "merging $($customMappings.Count) preserved custom entries"

  $merged = New-Object 'System.Collections.Generic.List[string]'
  $merged.Add('# Windows hosts file')
  $merged.Add("# Refreshed $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') by Update-Blocklist.ps1")
  $merged.Add('# Blocklist: StevenBlack unified hosts (https://github.com/StevenBlack/hosts)')
  $merged.Add('')
  $merged.Add('# ===== preserved local entries =====')
  foreach ($line in $custom) { $merged.Add($line) }
  $merged.Add('')
  $merged.Add('# ===== StevenBlack unified hosts =====')
  foreach ($line in $blocklist) { $merged.Add($line) }

  $backup = Join-Path $backupDir "hosts-$stamp.bak"
  Copy-Item -Path $hostsPath -Destination $backup -Force
  Write-Log "backed up current hosts to $backup"

  $hostsItem = Get-Item $hostsPath
  $hostsItem.Attributes = 'Normal'
  $hostsItem.IsReadOnly = $false

  $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
  [System.IO.File]::WriteAllLines($hostsPath, $merged, $utf8NoBom)
  Write-Log "wrote $($merged.Count) lines to $hostsPath ($((Get-Item $hostsPath).Length) bytes)"

  Get-ChildItem -Path $backupDir -Filter 'hosts-*.bak' |
    Sort-Object -Property LastWriteTime -Descending |
    Select-Object -Skip $MaxBackups |
    Remove-Item -Force
}
catch {
  Write-Log $_.Exception.Message 'ERROR'
  throw
}
finally {
  if (Test-Path $staging) {
    Remove-Item -Path $staging -Force -ErrorAction SilentlyContinue
  }
}

$flush = & ipconfig.exe /flushdns 2>&1
Write-Log ('DNS cache flushed: ' + (($flush | Select-String -Pattern 'Successfully flushed|Flushed').Count -gt 0))
