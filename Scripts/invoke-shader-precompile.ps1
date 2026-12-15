#Requires -Version 5.1
<#
.SYNOPSIS
  Refreshes the DirectX caches and opens NVIDIA App for a manual shader precompile.
.DESCRIPTION
  Runs directxdatabaseupdater.exe and dxgiadaptercache.exe from System32 and waits for each to finish.
  NVIDIA ships no CLI, registry trigger or scheduled task for Auto Shader Compilation (ASC), so the
  NVIDIA step only opens NVIDIA App and prints the click path.
  ASC needs driver 595.97 or newer and the NVIDIA App beta branch (Settings > About).
.PARAMETER SkipNvidia
  Only refresh the DirectX caches; do not open NVIDIA App.
.EXAMPLE
  .\invoke-shader-precompile.ps1 -WhatIf
.EXAMPLE
  .\invoke-shader-precompile.ps1 -SkipNvidia
#>
[CmdletBinding(SupportsShouldProcess)]
param(
  [switch]$SkipNvidia
)

$ErrorActionPreference = 'Stop'

foreach ($name in 'directxdatabaseupdater.exe', 'dxgiadaptercache.exe') {
  $exe = Join-Path $env:SystemRoot "System32\$name"
  if (-not (Test-Path -LiteralPath $exe)) {
    Write-Warning "$name not found at $exe; skipping."
    continue
  }
  if (-not $PSCmdlet.ShouldProcess($exe, 'Run and wait')) { continue }
  $proc = Start-Process -FilePath $exe -Wait -PassThru -WindowStyle Hidden
  if ($proc.ExitCode -ne 0) {
    Write-Warning "$name exited with code $($proc.ExitCode)."
  } else {
    Write-Host "$name finished (exit code 0)."
  }
}

if ($SkipNvidia) { return }

# shortcut: NVIDIA exposes no CLI for ASC, so this opens the app; replace if NVIDIA ships a trigger.
$app = Join-Path $env:ProgramFiles 'NVIDIA Corporation\NVIDIA App\CEF\NVIDIA App.exe'
if (-not (Test-Path -LiteralPath $app)) {
  Write-Warning "NVIDIA App not found at $app."
  return
}
if ($PSCmdlet.ShouldProcess($app, 'Start')) {
  Start-Process -FilePath $app
  Write-Host 'In NVIDIA App: Graphics > Global Settings > Shader Cache > Compile Now.'
  Write-Host 'If the option is missing, enable the beta branch first (Settings > About).'
}
