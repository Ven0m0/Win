#Requires -Version 5.1

<#
.SYNOPSIS
  Unified interactive System Settings Manager.
.DESCRIPTION
  Menu-driven apply/restore for performance, NVIDIA GPU, MSI mode, EDID override, gaming display,
  security hardening, system tweak, and Explorer settings. Self-elevates via Request-AdminElevation
  and creates a restore point before the menu opens.
  Replaces: settings.ps1, nvidia-settings.ps1, edid-manager.ps1, gaming-display.ps1, msi-mode.ps1,
  gpu-display-manager.ps1.
.EXAMPLE
  .\system-settings-manager.ps1
#>

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

. "$PSScriptRoot\Common.ps1"


#region Performance Settings
# Script-scoped so tests can redirect it.
$Script:CoreParkingBackupPath = Join-Path -Path $env:ProgramData -ChildPath 'Win\core-parking-backup.json'
$Script:CoreParkingSetting = 'CPMINCORES', 'CPMINCORES1'
$Script:PresenceWriterKey = ("HKLM\SOFTWARE\Microsoft\WindowsRuntime\ActivatableClassId\" +
  "Windows.Gaming.GameBar.PresenceServer.Internal.PresenceWriter")

function Get-PowerSettingIndex {
  # Returns AC/DC indexes of a sub_processor setting on the active scheme, or $null when it does not exist.
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$Setting)

  # 5.1 turns native stderr into a terminating error under 'Stop'; a missing setting must stay quiet.
  $ErrorActionPreference = 'Continue'
  $output = powercfg /qh scheme_current sub_processor $Setting 2>&1
  # Locale-independent: the current AC and DC indexes are the last two "0x..." values printed.
  $hex = @($output | ForEach-Object {
      if ("$_" -match ':\s*0x([0-9a-fA-F]+)\s*$') { [Convert]::ToInt64($Matches[1], 16) }
    })
  if ($hex.Count -lt 2) { return $null }
  [pscustomobject]@{ AC = $hex[-2]; DC = $hex[-1] }
}

function Set-PowerSettingIndex {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$Setting,
    [Parameter(Mandatory)][int64]$AC,
    [Parameter(Mandatory)][int64]$DC,
    [string]$Scheme = 'scheme_current'
  )

  $ErrorActionPreference = 'Continue'
  $ok = $true
  foreach ($mode in @(@('/setacvalueindex', $AC), @('/setdcvalueindex', $DC))) {
    $null = powercfg $mode[0] $Scheme sub_processor $Setting $mode[1] 2>&1
    if ($LASTEXITCODE -ne 0) {
      Write-Warning "powercfg $($mode[0]) $Setting failed (exit $LASTEXITCODE)"
      $ok = $false
    }
  }
  $ok
}

function Disable-CoreParking {
  [CmdletBinding()]
  param()

  # Record the originals once; a second run must not overwrite them with the already-modified values.
  if (-not (Test-Path -LiteralPath $Script:CoreParkingBackupPath)) {
    $backup = @{}
    # Pin the plan so a later plan switch cannot restore onto the wrong scheme.
    $active = powercfg /getactivescheme 2>&1 | Out-String
    if ($active -match '([0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})') { $backup['Scheme'] = $Matches[1] }
    foreach ($setting in $Script:CoreParkingSetting) {
      $index = Get-PowerSettingIndex -Setting $setting
      if ($index) { $backup[$setting] = @{ AC = $index.AC; DC = $index.DC } }
    }
    if ($backup.Count -gt 0) {
      $null = New-Item -ItemType Directory -Force -Path (Split-Path -Path $Script:CoreParkingBackupPath -Parent)
      $backup | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $Script:CoreParkingBackupPath -Encoding ASCII
    }
  }

  # CPMINCORES1 exists only on hybrid (P/E-core) CPUs; skip it quietly when absent.
  $null = Set-PowerSettingIndex -Setting 'CPMINCORES' -AC 100 -DC 100
  if (Get-PowerSettingIndex -Setting 'CPMINCORES1') {
    $null = Set-PowerSettingIndex -Setting 'CPMINCORES1' -AC 100 -DC 100
  }
  $null = powercfg /setactive scheme_current 2>&1
}

function Restore-CoreParking {
  [CmdletBinding()]
  param()

  if (-not (Test-Path -LiteralPath $Script:CoreParkingBackupPath)) {
    Write-Warning ("No core-parking backup at $Script:CoreParkingBackupPath; original values are unknown, " +
      "leaving CPMINCORES unchanged.")
    return
  }
  $backup = Get-Content -LiteralPath $Script:CoreParkingBackupPath -Raw | ConvertFrom-Json
  $scheme = if ($backup.Scheme) { $backup.Scheme } else { 'scheme_current' }
  $restoreArgs = @{ Scheme = $scheme }
  $failed = $false
  foreach ($setting in $Script:CoreParkingSetting) {
    $saved = $backup.$setting
    if ($saved -and -not (Set-PowerSettingIndex @restoreArgs -Setting $setting -AC $saved.AC -DC $saved.DC)) {
      $failed = $true
    }
  }
  $null = powercfg /setactive $scheme 2>&1
  if ($failed) {
    Write-Warning "Core parking restore incomplete; keeping $Script:CoreParkingBackupPath for a retry."
    return
  }
  Remove-Item -LiteralPath $Script:CoreParkingBackupPath -Force
}

function Set-PerformanceSetting {
  <#
  .SYNOPSIS
      Applies optimized performance settings for gaming
  #>
  [CmdletBinding(SupportsShouldProcess)]
  param()

  if (-not $PSCmdlet.ShouldProcess('Performance settings', 'Apply')) {
    return
  }

  Clear-Host
  Write-Host "Applying Performance Settings..." -ForegroundColor Cyan
  Write-Host ""

  Write-Host "  [*] Disabling hibernate..." -ForegroundColor Gray
  $null = powercfg /hibernate off 2>&1
  Set-RegistryValue -Path "HKLM\SYSTEM\CurrentControlSet\Control\Power" -Name "HibernateEnabled" `
    -Type REG_DWORD -Data "0"
  Set-RegistryValue -Path "HKLM\SYSTEM\CurrentControlSet\Control\Power" -Name "HibernateEnabledDefault" `
    -Type REG_DWORD -Data "0"

  Write-Host "  [*] Disabling lock option..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKLM\Software\Microsoft\Windows\CurrentVersion\Explorer\FlyoutMenuSettings" `
    -Name "ShowLockOption" -Type REG_DWORD -Data "0"

  Write-Host "  [*] Disabling sleep option..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\FlyoutMenuSettings" `
    -Name "ShowSleepOption" -Type REG_DWORD -Data "0"

  Write-Host "  [*] Disabling fast boot..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Power" -Name "HiberbootEnabled" `
    -Type REG_DWORD -Data "0"

  Write-Host "  [*] Disabling power throttling..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKLM\SYSTEM\CurrentControlSet\Control\Power\PowerThrottling" -Name "PowerThrottlingOff" `
    -Type REG_DWORD -Data "1"

  # djdallmann: Win11 parks cores even on High/Ultimate plans; undone by Restore-DefaultPerformanceSetting.
  Write-Host "  [*] Disabling core parking..." -ForegroundColor Gray
  Disable-CoreParking

  # PC-Tuning background trims.
  Write-Host "  [*] Disabling FTH, automatic maintenance, WU driver installs, Game Bar PresenceWriter..." `
    -ForegroundColor Gray
  Set-RegistryValue -Path "HKLM\SOFTWARE\Microsoft\FTH" -Name "Enabled" -Type REG_DWORD -Data "0"
  Set-RegistryValue -Path "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\Maintenance" `
    -Name "MaintenanceDisabled" -Type REG_DWORD -Data "1"
  Set-RegistryValue -Path "HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate" `
    -Name "ExcludeWUDriversInQualityUpdate" -Type REG_DWORD -Data "1"
  try {
    # TrustedInstaller-owned key: a denied write is expected on stock ACLs, so warn and continue.
    Set-RegistryValue -Path $Script:PresenceWriterKey -Name "ActivationType" -Type REG_DWORD -Data "0"
  } catch {
    $err = $_
    Write-Warning "PresenceWriter ActivationType not changed: $($err.Exception.Message)"
  }

  Write-Host "  [*] Enabling USB overclock compatibility..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKLM\SYSTEM\CurrentControlSet\Control\CI\Policy" -Name "WHQLSettings" `
    -Type REG_DWORD -Data "1"

  Write-Host "  [*] Disabling raw mouse throttling..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKCU\Control Panel\Mouse" -Name "RawMouseThrottleEnabled" -Type REG_DWORD -Data "0"

  Write-Host "  [*] Optimizing network adapter..." -ForegroundColor Gray
  Disable-NetAdapterBinding -Name "*" -ComponentID ms_server -ErrorAction SilentlyContinue

  Write-Host ""
  Write-Host "Performance settings applied." -ForegroundColor Green
  Write-Host ""
  Write-Host "Note: Some settings require a system restart to take effect." -ForegroundColor Yellow
}

function Restore-DefaultPerformanceSetting {
  <#
  .SYNOPSIS
      Restores default Windows performance settings
  #>
  [CmdletBinding(SupportsShouldProcess)]
  param()

  if (-not $PSCmdlet.ShouldProcess('Performance settings', 'Restore defaults')) {
    return
  }

  Clear-Host
  Write-Host "Restoring Default Performance Settings..." -ForegroundColor Cyan
  Write-Host ""

  Write-Host "  [*] Enabling hibernate..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKLM\SYSTEM\CurrentControlSet\Control\Power" -Name "HibernateEnabled" `
    -Type REG_DWORD -Data "1"
  Set-RegistryValue -Path "HKLM\SYSTEM\CurrentControlSet\Control\Power" -Name "HibernateEnabledDefault" `
    -Type REG_DWORD -Data "1"

  Write-Host "  [*] Enabling lock option..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKLM\Software\Microsoft\Windows\CurrentVersion\Explorer\FlyoutMenuSettings" `
    -Name "ShowLockOption" -Type REG_DWORD -Data "1"

  Write-Host "  [*] Enabling sleep option..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\FlyoutMenuSettings" `
    -Name "ShowSleepOption" -Type REG_DWORD -Data "1"

  Write-Host "  [*] Enabling fast boot..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Power" -Name "HiberbootEnabled" `
    -Type REG_DWORD -Data "1"

  Write-Host "  [*] Removing power throttling override..." -ForegroundColor Gray
  Remove-RegistryValue -Path "HKLM\SYSTEM\CurrentControlSet\Control\Power\PowerThrottling" -Name "PowerThrottlingOff"

  Write-Host "  [*] Restoring core parking..." -ForegroundColor Gray
  Restore-CoreParking

  Write-Host "  [*] Restoring FTH, maintenance, WU driver and PresenceWriter defaults..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKLM\SOFTWARE\Microsoft\FTH" -Name "Enabled" -Type REG_DWORD -Data "1"
  # Both are absent by default.
  Remove-RegistryValue -Path "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\Maintenance" `
    -Name "MaintenanceDisabled"
  Remove-RegistryValue -Path "HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate" `
    -Name "ExcludeWUDriversInQualityUpdate"
  try {
    Set-RegistryValue -Path $Script:PresenceWriterKey -Name "ActivationType" -Type REG_DWORD -Data "1"
  } catch {
    $err = $_
    Write-Warning "PresenceWriter ActivationType not restored: $($err.Exception.Message)"
  }

  Write-Host "  [*] Restoring USB settings..." -ForegroundColor Gray
  # Value is absent by default; writing 0 would leave a non-default value behind.
  Remove-RegistryValue -Path "HKLM\SYSTEM\CurrentControlSet\Control\CI\Policy" -Name "WHQLSettings"

  Write-Host "  [*] Re-enabling raw mouse throttling..." -ForegroundColor Gray
  Remove-RegistryValue -Path "HKCU\Control Panel\Mouse" -Name "RawMouseThrottleEnabled"

  Write-Host "  [*] Restoring network adapter..." -ForegroundColor Gray
  Enable-NetAdapterBinding -Name "*" -ComponentID ms_server -ErrorAction SilentlyContinue

  Write-Host ""
  Write-Host "Default performance settings restored." -ForegroundColor Green
  Write-Host ""
  Write-Host "Note: Some settings require a system restart to take effect." -ForegroundColor Yellow
}
#endregion


#region Explorer / Visual Effects Settings
function Set-ExplorerPerformanceSetting {
  <#
  .SYNOPSIS
      Trims Start menu ads/suggestions and reduces visual-effects overhead
  #>
  [CmdletBinding(SupportsShouldProcess)]
  param()

  if (-not $PSCmdlet.ShouldProcess('Explorer and visual-effects settings', 'Apply')) {
    return
  }

  Clear-Host
  Write-Host "Applying Explorer / Visual Effects Settings..." -ForegroundColor Cyan
  Write-Host ""

  Write-Host "  [*] Disabling Start menu ads and suggestions..." -ForegroundColor Gray
  $cdm = "HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager"
  foreach ($name in 'SoftLandingEnabled', 'SystemPaneSuggestionsEnabled', 'SilentInstalledAppsEnabled',
    'RotatingLockScreenEnabled', 'RotatingLockScreenOverlayEnabled') {
    Set-RegistryValue -Path $cdm -Name $name -Type REG_DWORD -Data "0"
  }
  Set-RegistryValue -Path "HKLM\SOFTWARE\Policies\Microsoft\Windows\CloudContent" `
    -Name "DisableWindowsSpotlightFeatures" -Type REG_DWORD -Data "1"

  Write-Host "  [*] Reducing visual-effects overhead..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects" `
    -Name "VisualFXSetting" -Type REG_DWORD -Data "3"
  Set-RegistryValue -Path "HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced" `
    -Name "TaskbarAnimations" -Type REG_DWORD -Data "0"
  Set-RegistryValue -Path "HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced" `
    -Name "ListviewShadow" -Type REG_DWORD -Data "0"
  Set-RegistryValue -Path "HKCU\Control Panel\Desktop\WindowMetrics" -Name "MinAnimate" -Type REG_SZ -Data "0"
  Set-RegistryValue -Path "HKCU\Control Panel\Desktop" -Name "MenuShowDelay" -Type REG_SZ -Data "0"

  Write-Host ""
  Write-Host "Explorer settings applied." -ForegroundColor Green
  Write-Host ""
  Write-Host "Note: Some settings require signing out or a restart to take effect." -ForegroundColor Yellow
}

function Restore-DefaultExplorerSetting {
  <#
  .SYNOPSIS
      Restores default Start menu suggestions and visual-effects settings
  #>
  [CmdletBinding(SupportsShouldProcess)]
  param()

  if (-not $PSCmdlet.ShouldProcess('Explorer and visual-effects settings', 'Restore defaults')) {
    return
  }

  Clear-Host
  Write-Host "Restoring Default Explorer Settings..." -ForegroundColor Cyan
  Write-Host ""

  Write-Host "  [*] Restoring Start menu suggestions..." -ForegroundColor Gray
  $cdm = "HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager"
  foreach ($name in 'SoftLandingEnabled', 'SystemPaneSuggestionsEnabled', 'SilentInstalledAppsEnabled',
    'RotatingLockScreenEnabled', 'RotatingLockScreenOverlayEnabled') {
    Remove-RegistryValue -Path $cdm -Name $name
  }
  Remove-RegistryValue -Path "HKLM\SOFTWARE\Policies\Microsoft\Windows\CloudContent" -Name "DisableWindowsSpotlightFeatures"

  Write-Host "  [*] Restoring visual effects..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects" `
    -Name "VisualFXSetting" -Type REG_DWORD -Data "0"
  Remove-RegistryValue -Path "HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced" -Name "TaskbarAnimations"
  Remove-RegistryValue -Path "HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced" -Name "ListviewShadow"
  Set-RegistryValue -Path "HKCU\Control Panel\Desktop\WindowMetrics" -Name "MinAnimate" -Type REG_SZ -Data "1"
  Set-RegistryValue -Path "HKCU\Control Panel\Desktop" -Name "MenuShowDelay" -Type REG_SZ -Data "400"

  Write-Host ""
  Write-Host "Default Explorer settings restored." -ForegroundColor Green
}
#endregion


#region Security Hardening
function Set-SecurityHardening {
  <#
  .SYNOPSIS
      Applies network/credential security hardening tweaks
  .PARAMETER IncludeOptInExtra
      Also apply opt-in extras that trade compatibility for security:
      SMB AES-256 cipher preference and disabling default admin shares
  #>
  [CmdletBinding(SupportsShouldProcess)]
  param(
    [switch]$IncludeOptInExtra
  )

  if (-not $PSCmdlet.ShouldProcess('Security hardening settings', 'Apply')) {
    return
  }

  Clear-Host
  Write-Host "Applying Security Hardening..." -ForegroundColor Cyan
  Write-Host ""

  Write-Host "  [*] Disabling SMB1..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKLM\System\CurrentControlSet\Services\LanmanServer\Parameters" -Name "SMB1" `
    -Type REG_DWORD -Data "0"

  Write-Host "  [*] Enforcing SMB signing..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKLM\System\CurrentControlSet\Services\LanmanWorkstation\Parameters" `
    -Name "RequireSecuritySignature" -Type REG_DWORD -Data "1"
  Set-RegistryValue -Path "HKLM\System\CurrentControlSet\Services\LanmanWorkstation\Parameters" `
    -Name "EnableSecuritySignature" -Type REG_DWORD -Data "1"
  Set-RegistryValue -Path "HKLM\System\CurrentControlSet\Services\LanmanServer\Parameters" `
    -Name "RequireSecuritySignature" -Type REG_DWORD -Data "1"
  Set-RegistryValue -Path "HKLM\System\CurrentControlSet\Services\LanmanServer\Parameters" `
    -Name "EnableSecuritySignature" -Type REG_DWORD -Data "1"

  Write-Host "  [*] Disabling WPAD..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKLM\Software\Microsoft\Windows\CurrentVersion\Internet Settings\Wpad" `
    -Name "WpadOverride" -Type REG_DWORD -Data "1"

  Write-Host "  [*] Disabling LLMNR..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKLM\Software\Policies\Microsoft\Windows NT\DNSClient" -Name "EnableMulticast" `
    -Type REG_DWORD -Data "0"

  Write-Host "  [*] Disabling WDigest cleartext credential caching..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKLM\System\CurrentControlSet\Control\SecurityProviders\Wdigest" `
    -Name "UseLogonCredential" -Type REG_DWORD -Data "0"

  if ($IncludeOptInExtra) {
    Write-Host "  [*] Preferring SMB AES-256 ciphers..." -ForegroundColor Gray
    Set-RegistryValue -Path "HKLM\System\CurrentControlSet\Services\LanmanWorkstation\Parameters" `
      -Name "CipherSuiteOrder" -Type REG_MULTI_SZ -Data "AES_256_GCM\0AES_256_CCM"
    Set-RegistryValue -Path "HKLM\System\CurrentControlSet\Services\LanmanServer\Parameters" `
      -Name "CipherSuiteOrder" -Type REG_MULTI_SZ -Data "AES_256_GCM\0AES_256_CCM"

    Write-Host "  [*] Disabling default admin shares..." -ForegroundColor Gray
    Set-RegistryValue -Path "HKLM\System\CurrentControlSet\Services\LanmanServer\Parameters" `
      -Name "AutoShareServer" -Type REG_DWORD -Data "0"
    Set-RegistryValue -Path "HKLM\System\CurrentControlSet\Services\LanmanServer\Parameters" `
      -Name "AutoShareWks" -Type REG_DWORD -Data "0"
  }

  Write-Host ""
  Write-Host "Security hardening applied." -ForegroundColor Green
  Write-Host ""
  Write-Host "Note: SMB1/signing changes require a restart to take effect." -ForegroundColor Yellow
}

function Restore-DefaultSecurityHardening {
  <#
  .SYNOPSIS
      Restores default network/credential security settings
  #>
  [CmdletBinding(SupportsShouldProcess)]
  param()

  if (-not $PSCmdlet.ShouldProcess('Security hardening settings', 'Restore defaults')) {
    return
  }

  Clear-Host
  Write-Host "Restoring Default Security Settings..." -ForegroundColor Cyan
  Write-Host ""

  Remove-RegistryValue -Path "HKLM\System\CurrentControlSet\Services\LanmanServer\Parameters" -Name "SMB1"
  Remove-RegistryValue -Path "HKLM\System\CurrentControlSet\Services\LanmanWorkstation\Parameters" `
    -Name "RequireSecuritySignature"
  Remove-RegistryValue -Path "HKLM\System\CurrentControlSet\Services\LanmanWorkstation\Parameters" `
    -Name "EnableSecuritySignature"
  Remove-RegistryValue -Path "HKLM\System\CurrentControlSet\Services\LanmanServer\Parameters" `
    -Name "RequireSecuritySignature"
  Remove-RegistryValue -Path "HKLM\System\CurrentControlSet\Services\LanmanServer\Parameters" `
    -Name "EnableSecuritySignature"
  Remove-RegistryValue -Path "HKLM\Software\Microsoft\Windows\CurrentVersion\Internet Settings\Wpad" `
    -Name "WpadOverride"
  Remove-RegistryValue -Path "HKLM\Software\Policies\Microsoft\Windows NT\DNSClient" -Name "EnableMulticast"
  Remove-RegistryValue -Path "HKLM\System\CurrentControlSet\Control\SecurityProviders\Wdigest" `
    -Name "UseLogonCredential"
  Remove-RegistryValue -Path "HKLM\System\CurrentControlSet\Services\LanmanWorkstation\Parameters" `
    -Name "CipherSuiteOrder"
  Remove-RegistryValue -Path "HKLM\System\CurrentControlSet\Services\LanmanServer\Parameters" `
    -Name "CipherSuiteOrder"
  Remove-RegistryValue -Path "HKLM\System\CurrentControlSet\Services\LanmanServer\Parameters" -Name "AutoShareServer"
  Remove-RegistryValue -Path "HKLM\System\CurrentControlSet\Services\LanmanServer\Parameters" -Name "AutoShareWks"

  Write-Host ""
  Write-Host "Default security settings restored." -ForegroundColor Green
  Write-Host ""
  Write-Host "Note: Some settings require a restart to take effect." -ForegroundColor Yellow
}
#endregion


#region System Tweaks
function Set-SystemTweak {
  <#
  .SYNOPSIS
      Applies miscellaneous QoL and Windows 11 feature tweaks
  #>
  [CmdletBinding(SupportsShouldProcess)]
  param()

  if (-not $PSCmdlet.ShouldProcess('System tweaks', 'Apply')) {
    return
  }

  Clear-Host
  Write-Host "Applying System Tweaks..." -ForegroundColor Cyan
  Write-Host ""

  Write-Host "  [*] Disabling reserved storage..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\ReserveManager" `
    -Name "ShippedWithReserves" -Type REG_DWORD -Data "0"

  Write-Host "  [*] Enabling full powerdown after shutdown..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" `
    -Name "PowerdownAfterShutdown" -Type REG_DWORD -Data "1"

  Write-Host "  [*] Enabling NumLock on startup..." -ForegroundColor Gray
  Set-RegistryValue -Path "Registry::HKEY_USERS\.DEFAULT\Control Panel\Keyboard" -Name "InitialKeyboardIndicators" `
    -Type REG_SZ -Data "2147483650"

  Write-Host "  [*] Disabling drive autorun..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer" `
    -Name "NoDriveTypeAutoRun" -Type REG_DWORD -Data "255"

  Write-Host "  [*] Skipping app relaunch after update reboot..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" -Name "RestartApps" `
    -Type REG_DWORD -Data "0"

  Write-Host "  [*] Fixing multi-monitor cursor deadzone jumping..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKCU\Control Panel\Cursors" -Name "CursorDeadzoneJumpingSetting" `
    -Type REG_DWORD -Data "0"

  Write-Host "  [*] Enabling scroll-inactive-window-under-cursor..." -ForegroundColor Gray
  Set-RegistryValue -Path "HKCU\Control Panel\Desktop" -Name "MouseWheelRouting" -Type REG_DWORD -Data "0"

  $osVersion = [Environment]::OSVersion.Version
  if ($osVersion.Major -eq 10 -and $osVersion.Build -ge 26100) {
    Write-Host "  [*] Enabling Windows 11 sudo command..." -ForegroundColor Gray
    Set-RegistryValue -Path "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Sudo" -Name "Enabled" `
      -Type REG_DWORD -Data "1"
  } else {
    Write-Verbose "Skipping sudo enable: requires Windows 11 24H2 (build 26100) or later"
  }

  Write-Host ""
  Write-Host "System tweaks applied." -ForegroundColor Green
}

function Restore-DefaultSystemTweak {
  <#
  .SYNOPSIS
      Restores default values for the miscellaneous system tweaks
  #>
  [CmdletBinding(SupportsShouldProcess)]
  param()

  if (-not $PSCmdlet.ShouldProcess('System tweaks', 'Restore defaults')) {
    return
  }

  Clear-Host
  Write-Host "Restoring Default System Tweaks..." -ForegroundColor Cyan
  Write-Host ""

  Remove-RegistryValue -Path "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\ReserveManager" -Name "ShippedWithReserves"
  Remove-RegistryValue -Path "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" -Name "PowerdownAfterShutdown"
  Remove-RegistryValue -Path "Registry::HKEY_USERS\.DEFAULT\Control Panel\Keyboard" -Name "InitialKeyboardIndicators"
  Remove-RegistryValue -Path "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer" -Name "NoDriveTypeAutoRun"
  Remove-RegistryValue -Path "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" -Name "RestartApps"
  Remove-RegistryValue -Path "HKCU\Control Panel\Cursors" -Name "CursorDeadzoneJumpingSetting"
  Remove-RegistryValue -Path "HKCU\Control Panel\Desktop" -Name "MouseWheelRouting"
  Remove-RegistryValue -Path "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Sudo" -Name "Enabled"

  Write-Host ""
  Write-Host "Default system tweaks restored." -ForegroundColor Green
}
#endregion


#region NVIDIA GPU Settings
function Set-P0State {
  [CmdletBinding(SupportsShouldProcess)]
  param([string]$Value)

  if ($PSCmdlet.ShouldProcess("NVIDIA GPU registry", "Set DisableDynamicPstate = $Value")) {
    $null = Set-NvidiaGpuRegistryValue -Name "DisableDynamicPstate" -Type REG_DWORD -Data $Value
  }

  Clear-Host
  Show-NvidiaGpuSetting -Setting "P0State"
}

function Set-HDCP {
  [CmdletBinding(SupportsShouldProcess)]
  param([string]$Value)

  if ($PSCmdlet.ShouldProcess("NVIDIA GPU registry", "Set RMHdcpKeyglobZero = $Value")) {
    $null = Set-NvidiaGpuRegistryValue -Name "RMHdcpKeyglobZero" -Type REG_DWORD -Data $Value
  }

  Clear-Host
  Show-NvidiaGpuSetting -Setting "HDCP"
}
#endregion


#region Menu System
function Show-PerformanceMenu {
  [CmdletBinding()]
  param()
  Show-Menu -Title "Performance Optimizations" -Options @(
    "Apply Performance Optimizations"
    "Restore Default Settings"
    "Back to Main Menu"
  )

  $choice = Get-MenuChoice -Min 1 -Max 3

  switch ($choice) {
    1 {
      Set-PerformanceSetting
      Wait-ForKeyPress -Message "Press Enter to continue..." -UseReadHost
    }
    2 {
      Restore-DefaultPerformanceSetting
      Wait-ForKeyPress -Message "Press Enter to continue..." -UseReadHost
    }
    3 { return }
  }
}

function Show-NvidiaMenu {
  [CmdletBinding()]
  param()
  while ($true) {
    $sigStatus = Get-NvidiaSignatureStatus
    $isSigEnabled = $sigStatus.GlobalOverride -and $sigStatus.ServiceOverride

    Show-Menu -Title "NVIDIA GPU Settings" -Options @(
      "P0 State (Highest Performance): On"
      "P0 State (Highest Performance): Default"
      "HDCP (Content Protection): Off"
      "HDCP (Content Protection): Default"
      "Driver Signature Override: $(if ($isSigEnabled) { 'Enabled' } else { 'Disabled' })"
      "XtremeG Custom Driver Installer"
      "View Current Settings"
      "Back to Main Menu"
    )

    $choice = Get-MenuChoice -Min 1 -Max 8

    switch ($choice) {
      1 { Set-P0State -Value "1"; Show-RestartRequired }
      2 { Set-P0State -Value "0"; Show-RestartRequired }
      3 { Set-HDCP -Value "1"; Show-RestartRequired }
      4 { Set-HDCP -Value "0"; Show-RestartRequired }
      5 {
        Set-NvidiaSignatureOverride -Enabled (-not $isSigEnabled)
        Show-RestartRequired
      }
      6 {
        $installerPath = "$PSScriptRoot\..\user\.dotfiles\config\nvidia\xtremeg-installer.ps1"
        if (Test-Path -Path $installerPath) {
          $psArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$installerPath`""
          Start-Process -FilePath powershell.exe -ArgumentList $psArgs -Verb RunAs
        }
        else {
          Write-Warning "XtremeG Installer not found at: $installerPath"
          Wait-ForKeyPress
        }
      }
      7 {
        Clear-Host
        Show-NvidiaGpuSetting
        $gStatus = if ($sigStatus.GlobalOverride) { 'Enabled' } else { 'Disabled' }
        $sStatus = if ($sigStatus.ServiceOverride) { 'Enabled' } else { 'Disabled' }
        Write-Host "Driver Signature Override - Global: $gStatus  Service: $sStatus" -ForegroundColor Cyan
        Wait-ForKeyPress -Message "Press any key to continue..." -UseReadHost
      }
      8 { return }
    }
  }
}

function Show-MSIMenu {
  [CmdletBinding()]
  param()
  Show-Menu -Title "MSI Mode Configuration" -Options @(
    "MSI Mode: On (Recommended)"
    "MSI Mode: Off"
    "Back to Main Menu"
  )

  $choice = Get-MenuChoice -Min 1 -Max 3

  switch ($choice) {
    1 { Set-MSIMode -Enable $true; Write-Host ""; Show-RestartRequired }
    2 { Set-MSIMode -Enable $false; Write-Host ""; Show-RestartRequired }
    3 { return }
  }
}

function Show-EDIDMenu {
  [CmdletBinding()]
  param()
  while ($true) {
    Show-Menu -Title "EDID Override Manager" -Options @(
      "Apply EDID Override (Fix stuttering)"
      "Remove EDID Override"
      "View Current Status"
      "Back to Main Menu"
    )

    $choice = Get-MenuChoice -Min 1 -Max 4
    Clear-Host

    switch ($choice) {
      1 { Set-EDIDOverride; Write-Host ""; Show-RestartRequired }
      2 { Remove-EDIDOverride; Write-Host ""; Show-RestartRequired }
      3 { Show-EDIDStatus; Wait-ForKeyPress -Message "Press Enter to continue..." -UseReadHost }
      4 { return }
    }
  }
}

function Show-GamingDisplayMenu {
  [CmdletBinding()]
  param()
  while ($true) {
    Show-Menu -Title "Gaming Display Optimizations" -Options @(
      "Fullscreen Optimizations: FSO (Default)"
      "Fullscreen Exclusive: FSE"
      "Multiplane Overlay: On"
      "Multiplane Overlay: Off"
      "Multiplane Overlay: Default"
      "View Current Settings"
      "Back to Main Menu"
    )

    $choice = Get-MenuChoice -Min 1 -Max 7

    switch ($choice) {
      1 { Set-FullscreenMode -Mode 'FSO'; Write-Host ""; Wait-ForKeyPress -Message "Press any key to continue..." }
      2 { Set-FullscreenMode -Mode 'FSE'; Write-Host ""; Wait-ForKeyPress -Message "Press any key to continue..." }
      3 { Set-MultiPlaneOverlay -Mode 'Enabled'; Write-Host ""; Show-RestartRequired }
      4 { Set-MultiPlaneOverlay -Mode 'Disabled'; Write-Host ""; Show-RestartRequired }
      5 { Set-MultiPlaneOverlay -Mode 'Default'; Write-Host ""; Show-RestartRequired }
      6 { Show-GamingDisplayStatus; Wait-ForKeyPress -Message "Press any key to continue..." }
      7 { return }
    }
  }
}

function Show-SecurityMenu {
  [CmdletBinding()]
  param()
  Show-Menu -Title "Security Hardening" -Options @(
    "Apply Security Hardening"
    "Apply Security Hardening (incl. opt-in SMB extras)"
    "Restore Default Settings"
    "Back to Main Menu"
  )

  $choice = Get-MenuChoice -Min 1 -Max 4

  switch ($choice) {
    1 {
      Set-SecurityHardening
      Wait-ForKeyPress -Message "Press Enter to continue..." -UseReadHost
    }
    2 {
      Set-SecurityHardening -IncludeOptInExtra
      Wait-ForKeyPress -Message "Press Enter to continue..." -UseReadHost
    }
    3 {
      Restore-DefaultSecurityHardening
      Wait-ForKeyPress -Message "Press Enter to continue..." -UseReadHost
    }
    4 { return }
  }
}

function Show-SystemTweaksMenu {
  [CmdletBinding()]
  param()
  Show-Menu -Title "System Tweaks" -Options @(
    "Apply System Tweaks"
    "Restore Default Settings"
    "Back to Main Menu"
  )

  $choice = Get-MenuChoice -Min 1 -Max 3

  switch ($choice) {
    1 {
      Set-SystemTweak
      Wait-ForKeyPress -Message "Press Enter to continue..." -UseReadHost
    }
    2 {
      Restore-DefaultSystemTweak
      Wait-ForKeyPress -Message "Press Enter to continue..." -UseReadHost
    }
    3 { return }
  }
}

function Show-ExplorerMenu {
  [CmdletBinding()]
  param()
  Show-Menu -Title "Explorer / Visual Effects" -Options @(
    "Apply Explorer Optimizations"
    "Restore Default Settings"
    "Back to Main Menu"
  )

  $choice = Get-MenuChoice -Min 1 -Max 3

  switch ($choice) {
    1 {
      Set-ExplorerPerformanceSetting
      Wait-ForKeyPress -Message "Press Enter to continue..." -UseReadHost
    }
    2 {
      Restore-DefaultExplorerSetting
      Wait-ForKeyPress -Message "Press Enter to continue..." -UseReadHost
    }
    3 { return }
  }
}

function Show-MainMenu {
  [CmdletBinding()]
  param()
  Show-Menu -Title "System Settings Manager - Select Category" -Options @(
    "Performance Optimizations"
    "NVIDIA GPU Settings"
    "MSI Mode Configuration"
    "EDID Override Manager"
    "Gaming Display Optimizations"
    "Security Hardening"
    "System Tweaks"
    "Explorer / Visual Effects"
    "Exit"
  )
}
#endregion


function Start-SystemSettingsManager {
  [CmdletBinding()]
  param()

  Request-AdminElevation
  Initialize-ConsoleUI -Title "System Settings Manager (Administrator)"
  # Most categories write HKLM; one restore point per session covers all of them.
  New-RestorePoint -Description "Before System Settings Manager"

  while ($true) {
    Show-MainMenu
    $choice = Get-MenuChoice -Min 1 -Max 9

    switch ($choice) {
      1 { Show-PerformanceMenu }
      2 { Show-NvidiaMenu }
      3 { Show-MSIMenu }
      4 { Show-EDIDMenu }
      5 { Show-GamingDisplayMenu }
      6 { Show-SecurityMenu }
      7 { Show-SystemTweaksMenu }
      8 { Show-ExplorerMenu }
      9 { exit }
    }
  }
}

if ($MyInvocation.InvocationName -ne '.') {
  Start-SystemSettingsManager
}
