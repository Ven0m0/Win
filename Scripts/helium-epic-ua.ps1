#Requires -Version 5.1
<#
.SYNOPSIS
  Adds --user-agent (Chrome UA) to every Helium launch point so Epic Games' hCaptcha passes.
.DESCRIPTION
  Helium's own UA handling fails hCaptcha Enterprise (imputnet/helium#2905); UA-switcher extensions did not
  help, the --user-agent switch does. The switch is global and only applies when the browser process
  starts, so it goes on every shortcut and on the registry link handlers. Idempotent: re-run after Helium
  updates, which can rewrite shortcuts and handlers.
.EXAMPLE
  pwsh -File helium-epic-ua.ps1 -WhatIf
.EXAMPLE
  pwsh -File helium-epic-ua.ps1 -Remove
.OUTPUTS
  System.String - one line per shortcut or registry handler that was changed.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
  # Strip the flag again instead of adding it
  [switch]$Remove
)

$ErrorActionPreference = 'Stop'
$exe = Join-Path -Path $env:LOCALAPPDATA -ChildPath 'imput\Helium\Application\chrome.exe'
# UA major must match the bundled Chromium: Sec-CH-UA reports the real one, and DataDome (SoundCloud) rejects
# a mismatch. chrome.exe carries Helium's own version, the version dirs' chrome.dll carries Chromium's.
$dlls = Join-Path -Path (Split-Path -Path $exe) -ChildPath '*\chrome.dll'
$major = @(Get-ChildItem -Path $dlls | ForEach-Object { ([version]$_.VersionInfo.ProductVersion).Major } |
    Sort-Object)[-1]
if (-not $major) { throw "No chrome.dll under $(Split-Path -Path $exe)" }
$ua = ('Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
  "Chrome/$major.0.0.0 Safari/537.36")
$flag = "--user-agent=`"$ua`""
$flagPattern = '\s*--user-agent=("[^"]*"|\S+)'


function Get-UaArgument ([string]$Arguments) {
  $clean = ($Arguments -replace $flagPattern, '').Trim()
  if ($Remove) {
    $clean
  } else {
    "$flag $clean".Trim()  # in front, because --single-argument %1 must stay last
  }
}


# Shortcuts: Start menu (incl. Helium Apps), desktop, quick launch, taskbar pins
$shell = New-Object -ComObject WScript.Shell
$dirs = @(
  (Join-Path -Path $env:APPDATA -ChildPath 'Microsoft\Windows\Start Menu'),
  (Join-Path -Path $env:USERPROFILE -ChildPath 'Desktop'),
  (Join-Path -Path $env:APPDATA -ChildPath 'Microsoft\Internet Explorer\Quick Launch')
)
$proxy = Join-Path -Path (Split-Path -Path $exe) -ChildPath 'chrome_proxy.exe'  # web-app shortcuts
# -Force: the taskbar pin folder (User Pinned) is hidden
foreach ($lnkFile in Get-ChildItem -Path $dirs -Recurse -Force -Filter '*.lnk' -ErrorAction SilentlyContinue) {
  $lnk = $shell.CreateShortcut($lnkFile.FullName)
  if ($lnk.TargetPath -notin $exe, $proxy) { continue }
  $new = Get-UaArgument $lnk.Arguments
  if (($new -ne $lnk.Arguments) -and $PSCmdlet.ShouldProcess($lnkFile.FullName, 'Set arguments')) {
    $lnk.Arguments = $new
    $lnk.Save()
    "LNK  $($lnkFile.FullName)"
  }
}

# Registry handlers: helium: protocol, HTML/PDF associations, StartMenuInternet
$keys = @(Get-ChildItem -Path 'HKCU:\Software\Classes' | Where-Object { $_.PSChildName -match '^Helium' }) +
  @(Get-ChildItem -Path 'HKCU:\Software\Clients\StartMenuInternet' -ErrorAction SilentlyContinue |
    Where-Object { $_.PSChildName -match '^Helium' })
$quotedExe = "`"$exe`""
foreach ($key in $keys) {
  $cmdKey = Join-Path -Path $key.PSPath -ChildPath 'shell\open\command'
  if (-not (Test-Path -Path $cmdKey)) { continue }
  $cmd = (Get-ItemProperty -Path $cmdKey).'(default)'
  if (-not $cmd -or -not $cmd.StartsWith($quotedExe)) { continue }
  $new = "$quotedExe $(Get-UaArgument $cmd.Substring($quotedExe.Length))".Trim()
  if (($new -ne $cmd) -and $PSCmdlet.ShouldProcess($cmdKey, 'Set open command')) {
    Set-ItemProperty -Path $cmdKey -Name '(default)' -Value $new
    "REG  $($key.PSChildName)"
  }
}
