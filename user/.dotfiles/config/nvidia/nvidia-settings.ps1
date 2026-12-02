#Requires -Version 5.1
<#
.SYNOPSIS
    Applies all tracked NVIDIA Inspector profiles and enables legacy sharpening.
.DESCRIPTION
    Imports every .nip profile under the tracked profiles\ folder via NvidiaProfileInspector.
    Elevates automatically if not already admin.
    The EnableGR535 (NIS/sharpen) registry override is NOT touched here; it is owned by the
    toggles\enable-nis-new.reg and toggles\disable-nis-new.reg pair so there is one source of truth.
.PARAMETER Mode
    Apply (default): imports every .nip profile.
    Restore: imports an empty Base Profile and removes this machine's EnableGR535 override.
.PARAMETER Unattended
    Skip the .nip profile import (it opens an Inspector GUI window that blocks until
    closed by hand); still applies the registry-only legacy sharpen toggle.
.EXAMPLE
    .\nvidia-settings.ps1
.EXAMPLE
    .\nvidia-settings.ps1 -Mode Restore
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
  [ValidateSet('Apply', 'Restore')]
  [string]$Mode = 'Apply',
  [switch]$Unattended
)

$ErrorActionPreference = 'Stop'

# Checked before elevating so machines without an NVIDIA GPU never see a UAC prompt or nvlddmkm writes.
$hasNvidiaGpu = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction SilentlyContinue |
  Where-Object { $_.Name -like '*NVIDIA*' }).Count -gt 0
if (-not $hasNvidiaGpu) {
  Write-Warning '  [SKIP] NVIDIA settings - no NVIDIA GPU detected.'
  return
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
  [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin) {
  $argList = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Mode $Mode"
  if ($Unattended) { $argList += ' -Unattended' }
  Start-Process -FilePath 'pwsh.exe' -ArgumentList $argList -Verb RunAs -Wait
  return
}

function Resolve-NvidiaProfileInspector {
  <#
  .SYNOPSIS
      Resolves the nvpi-r.exe path for the NVPI Revamped winget package
      (xHybred.NVPIRevamped, installed by Scripts/packages.psd1).
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param()

  $wingetLinks = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links'
  if ((Test-Path $wingetLinks) -and ($env:PATH -notlike "*$wingetLinks*")) {
    $env:PATH = "$wingetLinks;$env:PATH"
  }
  $wingetLinksMachine = Join-Path $env:ProgramFiles 'WinGet\Links'
  if ((Test-Path $wingetLinksMachine) -and ($env:PATH -notlike "*$wingetLinksMachine*")) {
    $env:PATH = "$wingetLinksMachine;$env:PATH"
  }

  $nvpiCmd = Get-Command -Name 'nvpi-r' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $nvpiCmd) {
    return $null
  }
  return $nvpiCmd.Source
}

$inspectorExe = Resolve-NvidiaProfileInspector
if (-not $inspectorExe) {
  Write-Warning '  [SKIP] NVIDIA settings - nvpi-r.exe not found. Install NVPI Revamped (winget install xHybred.NVPIRevamped) and re-run.'
  return
}
$profilesDir = Join-Path $PSScriptRoot 'profiles'
$drsPath = 'C:\ProgramData\NVIDIA Corporation\Drs'

if (Test-Path $drsPath) {
  Get-ChildItem -Path $drsPath -Recurse | Unblock-File
}

switch ($Mode) {
  'Apply' {
    $nipFiles = Get-ChildItem -Path $profilesDir -Filter '*.nip' -ErrorAction SilentlyContinue
    if (-not $nipFiles) {
      Write-Warning "  [SKIP] NVIDIA Inspector settings - no .nip files found in: $profilesDir"
      return
    }
    if ($Unattended) {
      Write-Warning "  [SKIP] NVIDIA Inspector profile import - opens a GUI window that blocks unattended runs; re-run '.\nvidia-settings.ps1' manually to import $($nipFiles.Count) profile(s)."
    } else {
      foreach ($nipFile in $nipFiles) {
        if ($PSCmdlet.ShouldProcess($nipFile.Name, 'Import NVIDIA Inspector profile')) {
          Start-Process -FilePath $inspectorExe -ArgumentList "`"$($nipFile.FullName)`"" -Wait
          Write-Host "  [OK] Imported $($nipFile.Name)" -ForegroundColor Green
        }
      }
    }
    Write-Host '  [OK] NVIDIA Inspector settings applied' -ForegroundColor Green
    Write-Host ("  [i] NIS/sharpen (EnableGR535) is owned by toggles\enable-nis-new.reg and " +
      'toggles\disable-nis-new.reg; this script no longer writes it.') -ForegroundColor DarkGray
  }
  'Restore' {
    $defaultNip = Join-Path $env:TEMP 'Inspector_Default.nip'
    $defaultXml = @'
<?xml version="1.0" encoding="utf-16"?>
<ArrayOfProfile>
  <Profile>
    <ProfileName>Base Profile</ProfileName>
    <Executeables />
    <Settings />
  </Profile>
</ArrayOfProfile>
'@
    if ($PSCmdlet.ShouldProcess('NVIDIA Base Profile', 'Clear tracked profile settings')) {
      Set-Content -Path $defaultNip -Value $defaultXml -Encoding Unicode -Force
      Start-Process -FilePath $inspectorExe -ArgumentList "`"$defaultNip`"" -Wait
      Write-Host '  [OK] Empty Base Profile imported' -ForegroundColor Green
      Write-Warning ('  [i] NVPI only writes the settings listed in the imported profile, so per-game ' +
        'values are not reset. Open Inspector and delete the game profiles to fully revert.')
    }
    # Restore means "remove the override", not "write the opposite value".
    foreach ($ftsKey in @(
        'HKLM\SYSTEM\CurrentControlSet\Services\nvlddmkm\FTS',
        'HKLM\SYSTEM\CurrentControlSet\Services\nvlddmkm\Parameters\FTS')) {
      if ($PSCmdlet.ShouldProcess("$ftsKey\EnableGR535", 'Remove override')) {
        $null = & reg.exe delete $ftsKey /v 'EnableGR535' /f 2>&1
        if ($LASTEXITCODE -eq 0) {
          Write-Host "  [OK] Removed EnableGR535 from $ftsKey" -ForegroundColor Green
        } else {
          Write-Host "  [i] EnableGR535 already absent from $ftsKey" -ForegroundColor DarkGray
        }
      }
    }
  }
}
