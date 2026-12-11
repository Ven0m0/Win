#Requires -Version 5.1
<#
.SYNOPSIS
  Refreshes the Windows hosts file from the StevenBlack unified hosts list.

.DESCRIPTION
  Downloads the consolidated hosts file published by
  https://github.com/StevenBlack/hosts, merges the locally preserved entries in
  custom-hosts.txt plus the repo hostlist sources in .\lists, and replaces the
  Windows hosts file.

  Each file in .\lists holds one domain per line. Lines starting with #, ! or [
  are ignored, inline # comments are stripped, and wildcard or regex rules are
  skipped because a hosts file cannot express them.

  The previous hosts file is copied to .\backups before it is replaced, and a
  run log is appended to .\logs\update.log. The staged download is validated
  before it is merged so a failed or empty download never wipes the hosts file.

  Duplicate domains are dropped: a domain already covered by custom-hosts.txt
  or the StevenBlack list is not added again from .\lists.

  Domains in allowlist.txt (same format as .\lists) are removed from the
  StevenBlack download and from .\lists. custom-hosts.txt is not filtered.

.PARAMETER InstallDir
  Folder holding this script, updateHostsWindows.ps1, custom-hosts.txt, lists,
  backups and logs. Defaults to the folder that contains this script.

.PARAMETER MaxBackups
  How many timestamped hosts backups to keep. Older backups are removed.

.EXAMPLE
  .\Update-Blocklist.ps1 -Verbose
  Downloads, merges and installs the blocklist.

.EXAMPLE
  .\Update-Blocklist.ps1 -WhatIf
  Downloads and merges in memory, reporting counts, but leaves the hosts file
  and the DNS cache untouched.

.OUTPUTS
  None. Writes the hosts file, backups and logs.
#>
[CmdletBinding(SupportsShouldProcess)]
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
$allowPath = Join-Path $InstallDir 'allowlist.txt'
$listsDir = Join-Path $InstallDir 'lists'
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
# -WhatIf only merges in memory, so it is allowed in an unelevated shell.
if (-not $WhatIfPreference) {
  $identity = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent()
  )
  if (-not $identity.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Update-Blocklist.ps1 must run elevated (it replaces the system hosts file).'
  }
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

function Get-HostsDomain {
  <#
  .SYNOPSIS
    Extracts the domain names mapped by a hosts line.
  .DESCRIPTION
    Returns every host name after the IP in a hosts-style line, or $null when
    the line is not a mapping. Trailing comments are removed.
  .PARAMETER Line
    One line of a hosts file.
  #>
  param(
    [Parameter(Mandatory)][string]$Line
  )
  if ($Line -match '^\s*(?:0\.0\.0\.0|127\.0\.0\.1|::1|::)\s+(?<names>.+)$') {
    $names = ($Matches['names'] -split '#', 2)[0]
    return @($names -split '\s+' | Where-Object { $_ })
  }
  return $null
}

function Read-DomainList {
  <#
  .SYNOPSIS
    Parses a plain domain list into unique hostnames.
  .DESCRIPTION
    Accepts one domain per line or hosts-style mappings. Blank lines, comments
    (#, !, [), inline # comments and rules a hosts file cannot express
    (wildcards, regex, URL syntax) are dropped; dropped rules are reported in
    Skipped so the caller can log them.
  .PARAMETER Path
    Full path to the domain list.
  .OUTPUTS
    One object with Name, Domains and Skipped.
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param(
    [Parameter(Mandatory)][string]$Path
  )
  # Host label rules: alphanumerics, underscore and hyphens, at least one dot.
  $domainPattern = '^[a-z0-9_](?:[a-z0-9._-]*[a-z0-9_])?$'
  $domains = [System.Collections.Generic.List[string]]::new()
  $skipped = [System.Collections.Generic.List[string]]::new()
  $seen = [System.Collections.Generic.HashSet[string]]::new(
    [System.StringComparer]::OrdinalIgnoreCase
  )
  foreach ($raw in [System.IO.File]::ReadAllLines($Path)) {
    $line = $raw.Trim()
    if (-not $line) { continue }
    if ($line[0] -eq '#' -or $line[0] -eq '!' -or $line[0] -eq '[') { continue }
    $line = ($line -split '\s*#', 2)[0].Trim()
    if (-not $line) { continue }
    $mapped = Get-HostsDomain -Line $line
    if ($mapped) {
      $candidates = @($mapped)
    } else {
      $candidates = @($line)
    }
    foreach ($candidate in $candidates) {
      $hostName = $candidate.Trim().ToLowerInvariant()
      if (-not $hostName.Contains('.')) {
        $skipped.Add($candidate)
      } elseif ($hostName -notmatch $domainPattern) {
        $skipped.Add($candidate)
      } elseif ($seen.Add($hostName)) {
        $domains.Add($hostName)
      }
    }
  }
  [pscustomobject]@{
    Name    = Split-Path -Leaf $Path
    Domains = $domains.ToArray()
    Skipped = $skipped.ToArray()
  }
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

  # allowlist.txt unblocks domains from the download and .\lists; custom-hosts.txt still wins.
  $allowed = [System.Collections.Generic.HashSet[string]]::new(
    [System.StringComparer]::OrdinalIgnoreCase
  )
  if (Test-Path $allowPath) {
    foreach ($domain in (Read-DomainList -Path $allowPath).Domains) {
      $null = $allowed.Add($domain)
    }
  }
  if ($allowed.Count -gt 0) {
    $before = $blocklist.Count
    $blocklist = @(foreach ($line in $blocklist) {
        if ($line -match '^\s*(?:0\.0\.0\.0|127\.0\.0\.1)\s+(\S+)' -and $allowed.Contains($Matches[1])) {
          continue
        }
        $line
      })
    Write-Log "allowlist.txt: $($allowed.Count) domains, removed $($before - $blocklist.Count) downloaded entries"
  }

  # Domains the download already covers, so repo lists never duplicate them.
  $covered = [System.Collections.Generic.HashSet[string]]::new(
    [System.StringComparer]::OrdinalIgnoreCase
  )
  foreach ($line in $blocked) {
    $parts = $line.Trim() -split '\s+'
    for ($index = 1; $index -lt $parts.Count; $index++) {
      $null = $covered.Add($parts[$index].ToLowerInvariant())
    }
  }

  $custom = @()
  if (Test-Path $customPath) {
    $custom = [System.IO.File]::ReadAllLines($customPath)
  }
  $customMappings = @($custom | Where-Object { $_ -match '^\s*(0\.0\.0\.0|127\.0\.0\.1|::1)\s+\S' })
  foreach ($line in $customMappings) {
    $customDomains = Get-HostsDomain -Line $line
    if ($customDomains) {
      foreach ($domain in $customDomains) {
        $null = $covered.Add($domain.ToLowerInvariant())
      }
    }
  }
  Write-Log "merging $($customMappings.Count) preserved custom entries"
  # Marking allowed domains as covered keeps .\lists from re-adding them.
  foreach ($domain in $allowed) {
    $null = $covered.Add($domain)
  }

  $extraSources = [System.Collections.Generic.List[object]]::new()
  $extraTotal = 0
  if (Test-Path $listsDir -PathType Container) {
    $listFiles = @(Get-ChildItem -Path $listsDir -Filter '*.txt' -File | Sort-Object -Property Name)
    foreach ($listFile in $listFiles) {
      $parsed = Read-DomainList -Path $listFile.FullName
      $fresh = [System.Collections.Generic.List[string]]::new()
      foreach ($domain in $parsed.Domains) {
        if ($covered.Add($domain)) {
          $fresh.Add($domain)
        }
      }
      if ($parsed.Skipped.Count -gt 0) {
        $rules = $parsed.Skipped -join '; '
        Write-Log "$($parsed.Name): skipped $($parsed.Skipped.Count) non-hosts rule(s): $rules" 'WARN'
      }
      Write-Log "$($parsed.Name): $($parsed.Domains.Count) domains, $($fresh.Count) new"
      $extraSources.Add([pscustomobject]@{
          Name    = $parsed.Name
          Domains = $fresh.ToArray()
        })
      $extraTotal += $fresh.Count
    }
  } else {
    Write-Log "no list directory at $listsDir; skipping repo hostlist sources" 'WARN'
  }
  Write-Log "repo hostlist sources contributed $extraTotal new entries"

  $merged = New-Object 'System.Collections.Generic.List[string]'
  $merged.Add('# Windows hosts file')
  $merged.Add("# Refreshed $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') by Update-Blocklist.ps1")
  $merged.Add('# Blocklist: StevenBlack unified hosts (https://github.com/StevenBlack/hosts)')
  $merged.Add('')
  $merged.Add('# ===== preserved local entries =====')
  foreach ($line in $custom) { $merged.Add($line) }
  foreach ($source in $extraSources) {
    $merged.Add('')
    $merged.Add("# ===== repo hostlist: $($source.Name) =====")
    foreach ($domain in $source.Domains) {
      $merged.Add("0.0.0.0 $domain")
    }
  }
  $merged.Add('')
  $merged.Add('# ===== StevenBlack unified hosts =====')
  foreach ($line in $blocklist) { $merged.Add($line) }

  if (-not $PSCmdlet.ShouldProcess($hostsPath, 'Replace with merged blocklist')) {
    Write-Log "what-if: merged $($merged.Count) lines but left the hosts file untouched"
    return
  }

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

if ($PSCmdlet.ShouldProcess('DNS client cache', 'Flush')) {
  $flush = & ipconfig.exe /flushdns 2>&1
  $flushed = ($flush | Select-String -Pattern 'Successfully flushed|Flushed').Count -gt 0
  Write-Log "DNS cache flushed: $flushed"
}
