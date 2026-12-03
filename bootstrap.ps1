#!/usr/bin/env pwsh
<#
.SYNOPSIS
    Standalone bootstrap: installs prerequisites and clones the dotfiles repo on a clean Windows install.
.DESCRIPTION
    Single entry point for a brand-new Windows machine with nothing installed. It ensures
    winget, Git, Python, mise, and uv are present, shallow-clones the dotfiles repository
    into $env:USERPROFILE\project\Win, then chains into Scripts/Setup-Win11.ps1 for the full
    machine setup (debloat, software catalog, mise-managed dotbot config deploy, WSL2).

    Usage from PowerShell (run as admin or script will self-elevate):
    ```powershell
    iwr https://raw.githubusercontent.com/Ven0m0/Win/main/bootstrap.ps1 -UseBasicParsing | iex
    ```

    SECURITY NOTE: the `iwr | iex` one-liner above executes remote content with no
    checksum or signature verification. For a safer install, download a tagged release
    and verify its published SHA256 first, or clone the repo (`git clone`) and run
    this script locally after reviewing it.
.PARAMETER Unattended
    Skip all prompts and use defaults (no user interaction).
.PARAMETER Force
    Re-run setup even if already configured.
.PARAMETER SkipWingetTools
    Skip installing tools via winget (use existing installations).
.PARAMETER SkipWSL
    Skip WSL2 installation/configuration.
.PARAMETER SkipPackages
    Skip the full software installation phase (Install-Packages.ps1).
.PARAMETER SkipDebloat
    Skip the Windows debloat phase (debloat-windows.ps1).
.EXAMPLE
    ./bootstrap.ps1 -Unattended
    Runs the whole clean-install chain without prompting for WSL2.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$Unattended,
    [switch]$Force,
    [switch]$SkipWingetTools,
    [switch]$SkipWSL,
    [switch]$SkipPackages,
    [switch]$SkipDebloat
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$env:MISE_YES = '1'

function Write-Info($msg) { Write-Host "[INFO] $msg" -ForegroundColor Cyan }
function Write-Ok($msg)   { Write-Host "[OK] $msg" -ForegroundColor Green }
function Write-Fail($msg) { Write-Host "[FAIL] $msg" -ForegroundColor Red }
function Write-Warn($msg) { Write-Host "[WARN] $msg" -ForegroundColor Yellow }

function Update-SessionPath {
    <#
    .SYNOPSIS
        Refreshes $env:PATH from the registry so tools installed by winget in this
        process become resolvable without restarting the shell.
    #>
    $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $user = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:PATH = ($machine, $user, $env:PATH -join ';')
}

# Duplicated on purpose: this script is the internet entry point and can run before the repo is cloned,
# so it cannot dot-source Scripts/Common.ps1 (see Install-WingetTool there for the repo-side policy).
function Install-WingetPackage {
    <#
    .SYNOPSIS
        Installs a package via winget if its command isn't already resolvable.
    .PARAMETER Command
        Command name to check for on PATH before installing.
    .PARAMETER Id
        Winget package identifier.
    .PARAMETER Name
        Human-readable name for output messages.
    .OUTPUTS
        System.Boolean. True when the package is installed (or already was).
    #>
    param(
        [Parameter(Mandatory)][string]$Command,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Name
    )
    $existing = Get-Command $Command -ErrorAction SilentlyContinue
    # Fresh Windows ships a python.exe Store stub under WindowsApps that is not a real interpreter.
    if ($existing -and $existing.Source -notlike '*\Microsoft\WindowsApps\*') {
        Write-Ok "$Name is already installed"
        return $true
    }
    Write-Info "Installing $Name via winget..."
    winget install --id $Id --silent --accept-source-agreements --accept-package-agreements | Out-Null
    # Same success set as Scripts/Common.ps1 Install-WingetTool: installed, already installed, no applicable installer.
    if ($LASTEXITCODE -notin @(0, -1978335189, -1978335230)) {
        Write-Fail "Failed to install $Name (exit code $LASTEXITCODE)"
        return $false
    }
    Update-SessionPath
    if (-not (Get-Command $Command -ErrorAction SilentlyContinue)) {
        Write-Warn "$Name installed but '$Command' not yet resolvable in this session (restart terminal if later steps fail)"
    }
    Write-Ok "$Name installed"
    return $true
}

function Install-Winget {
    <#
    .SYNOPSIS
        Installs the winget CLI from the latest microsoft/winget-cli GitHub release.
    .DESCRIPTION
        Downloads the release msixbundle, requires a published sha256 digest, verifies it, and
        registers the package. Used only when winget is missing (old Windows 10 images, cleaned images).
    .OUTPUTS
        System.Boolean. True when the package was installed.
    #>
    param([string]$Method = 'msix')
    if ($Method -eq 'msix') {
        # GitHub latest release method
        $releasesUrl = "https://api.github.com/repos/microsoft/winget-cli/releases/latest"
        try {
            $releases = Invoke-RestMethod -Uri $releasesUrl -UseBasicParsing
            $asset = $releases.assets |
              Where-Object { $_.browser_download_url -like '*msixbundle' } |
              Select-Object -First 1
            if ($asset) {
                Write-Info "Downloading winget from $($asset.browser_download_url)..."
                $tempFile = Join-Path $env:TEMP "winget.msixbundle"
                Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $tempFile -UseBasicParsing
                # This runs elevated: refuse to install an unverified package.
                if ($asset.digest -notmatch '^sha256:(?<hash>[0-9a-fA-F]{64})$') {
                    Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue
                    throw "No sha256 digest published for $($asset.name); refusing to install it."
                }
                $actualHash = (Get-FileHash -LiteralPath $tempFile -Algorithm SHA256).Hash
                if ($actualHash -ne $Matches.hash) {
                    Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue
                    throw "SHA256 mismatch for $($asset.name): expected $($Matches.hash), got $actualHash"
                }
                Write-Info 'SHA256 verified against release digest.'
                Write-Info 'Installing winget (this may take a minute)...'
                Add-AppxPackage -Path $tempFile -ErrorAction Stop
                Remove-Item $tempFile -Force
                return $true
            }
        } catch {
            Write-Warn "MSIX installation failed: $_"
        }
    }
    return $false
}

function Invoke-BootstrapElevation {
    <#
    .SYNOPSIS
        Relaunches this script from a file with admin rights when needed.
    .DESCRIPTION
        Under `iwr | iex` there is no script file ($PSCommandPath is empty), so the script is
        fetched to a temp file first; relaunching `-File ""` would do nothing useful.
    .PARAMETER BoundParameters
        Parameters bound to this invocation, forwarded to the relaunched copy.
    .OUTPUTS
        System.Boolean. True when a relaunch was started, false when already elevated from a file.
    #>
    param([hashtable]$BoundParameters = @{})

    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
      [Security.Principal.WindowsBuiltInRole]::Administrator
    )
    $runFromFile = [bool]$PSCommandPath
    if (-not $isAdmin -or -not $runFromFile) {
        $scriptFile = $PSCommandPath
        if (-not $runFromFile) {
            Write-Info 'Running from a pipe (iex): saving bootstrap.ps1 to a temp file to relaunch...'
            $tempName = 'bootstrap-' + [guid]::NewGuid().ToString('N') + '.ps1'
            $scriptFile = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath $tempName
            $ProgressPreference = 'SilentlyContinue'
            $rawUrl = 'https://raw.githubusercontent.com/Ven0m0/Win/main/bootstrap.ps1'
            Invoke-WebRequest -Uri $rawUrl -OutFile $scriptFile -UseBasicParsing
        }
        $pwshCmd = Get-Command pwsh -ErrorAction SilentlyContinue
        $shell = if ($pwshCmd) { $pwshCmd.Source } else { 'PowerShell.exe' }
        $argList = "-NoProfile -ExecutionPolicy Bypass -File `"$scriptFile`""
        foreach ($key in $BoundParameters.Keys) {
            if ($BoundParameters[$key]) { $argList += " -$key" }
        }
        if ($isAdmin) {
            Write-Info 'Relaunching from file...'
            Start-Process $shell -ArgumentList $argList -NoNewWindow -Wait
        } else {
            Write-Info 'Administrator privileges required. Relaunching...'
            Start-Process $shell -ArgumentList $argList -Verb RunAs
        }
        # `exit` would close the user's shell when this text was piped into iex; `return` only ends the script.
        return $true
    }
    return $false
}

function Add-GitToPath {
    <#
    .SYNOPSIS
        Makes git resolvable in this session, including right after a winget install.
    .DESCRIPTION
        winget writes the machine PATH but the running process keeps its old copy. When git is not
        on PATH, probe the default Git install locations and prepend the first hit.
    .OUTPUTS
        System.Boolean. True when git is resolvable.
    #>
    if (Get-Command git -ErrorAction SilentlyContinue) { return $true }
    foreach ($root in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if (-not $root) { continue }
        $candidate = Join-Path -Path $root -ChildPath 'Git\cmd\git.exe'
        if (Test-Path -LiteralPath $candidate) {
            $env:PATH = (Split-Path -Path $candidate -Parent) + ';' + $env:PATH
            return $true
        }
    }
    return $false
}

function Initialize-Prerequisites {
    <#
    .SYNOPSIS
        Installs the tools this repository needs before it can clone and deploy itself.
    .OUTPUTS
        System.Boolean. False when Git could not be installed.
    #>
    Write-Info 'Installing prerequisites...'

    $prereqs = @(
        @{ Command = 'git';    Id = 'Git.Git';            Name = 'Git' },
        @{ Command = 'python'; Id = 'Python.Python.3.14'; Name = 'Python 3.14' },
        @{ Command = 'mise';   Id = 'jdx.mise';            Name = 'mise' },
        @{ Command = 'uv';     Id = 'astral-sh.uv';        Name = 'uv' }
    )

    $gitReady = $true
    foreach ($prereq in $prereqs) {
        $ok = Install-WingetPackage -Command $prereq.Command -Id $prereq.Id -Name $prereq.Name
        if (-not $ok -and $prereq.Command -eq 'git') { $gitReady = $false }
    }

    # winget only updates the registry PATH; the clone and the setup child process need it now.
    Update-SessionPath

    if (-not $gitReady) {
        Write-Fail 'Git is required to clone the repository. Install it manually and re-run.'
        return $false
    }
    return $true
}

function Sync-Repository {
    <#
    .SYNOPSIS
        Clones the dotfiles repository, or pulls into the existing shallow clone.
    .OUTPUTS
        System.String. Repository directory, or $null when the clone failed.
    #>
    if (-not (Add-GitToPath)) {
        Write-Fail 'Git is installed but not resolvable in this session. Restart the terminal and re-run.'
        return $null
    }

    $projectRoot = Join-Path $env:USERPROFILE 'project'
    $repoDir = Join-Path $projectRoot 'Win'
    $repoUrl = 'https://github.com/Ven0m0/Win.git'

    if (-not (Test-Path $projectRoot)) {
        Write-Info "Creating project directory: $projectRoot"
        $null = New-Item -ItemType Directory -Path $projectRoot -Force
    }

    Write-Info 'Cloning dotfiles repository...'
    if (Test-Path $repoDir) {
        Write-Info 'Repository already exists - pulling updates...'
        git -C $repoDir pull --depth 1
        if ($LASTEXITCODE -ne 0) {
            Write-Warn "Pull failed (exit $LASTEXITCODE), attempting fresh clone"
            Remove-Item $repoDir -Recurse -Force -ErrorAction SilentlyContinue
        } else {
            Write-Ok 'Repository updated'
        }
    }

    if (-not (Test-Path $repoDir)) {
        git clone --depth 1 $repoUrl $repoDir
        if ($LASTEXITCODE -ne 0) {
            Write-Fail "Failed to clone repository (exit code $LASTEXITCODE)"
            return $null
        }
        Write-Ok 'Repository cloned'
    }
    return $repoDir
}

function Start-FullSetup {
    <#
    .SYNOPSIS
        Runs Scripts/Setup-Win11.ps1 from the cloned repository.
    .PARAMETER RepoDir
        Repository root that contains Scripts/Setup-Win11.ps1.
    .PARAMETER SetupParameters
        Parameters forwarded to Setup-Win11.ps1.
    .OUTPUTS
        System.Boolean. False when the setup script is missing or reported failures.
    #>
    param(
        [Parameter(Mandatory)][string]$RepoDir,
        [hashtable]$SetupParameters = @{}
    )

    $setupScript = Join-Path $RepoDir 'Scripts\Setup-Win11.ps1'
    if (-not (Test-Path $setupScript)) {
        Write-Fail "Setup-Win11.ps1 not found at: $setupScript"
        return $false
    }

    Write-Info 'Running full Windows 11 setup...'
    # Setup-Win11 reports through its exit code; reset it so a script that returns without exiting
    # cannot inherit a stale nonzero value from an earlier native command.
    $global:LASTEXITCODE = 0
    & $setupScript @SetupParameters
    if ($LASTEXITCODE -ne 0) {
        Write-Fail 'Windows 11 setup reported failure(s). Review the summary above.'
        return $false
    }
    return $true
}

function Invoke-Bootstrap {
    <#
    .SYNOPSIS
        Runs the clean-install chain: winget, prerequisites, clone, full setup.
    .OUTPUTS
        System.Boolean. True when the chain completed (or handed off to an elevated copy).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [switch]$Unattended,
        [switch]$Force,
        [switch]$SkipWingetTools,
        [switch]$SkipWSL,
        [switch]$SkipPackages,
        [switch]$SkipDebloat
    )

    if (Invoke-BootstrapElevation -BoundParameters $PSBoundParameters) { return $true }

    Write-Host ''
    Write-Host '=== Ven0m0/Win - One-Command Bootstrap ===' -ForegroundColor Cyan
    Write-Host ''

    # -------------------------------------------------------------------------
    # Step 1: Ensure winget (pre-requisite for everything below)
    # -------------------------------------------------------------------------
    Write-Info 'Checking for winget...'
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        Write-Info 'winget not found - installing...'
        if (-not (Install-Winget)) {
            Write-Fail 'Failed to install winget automatically.'
            Write-Host '  Please install winget manually from: https://aka.ms/getwinget' -ForegroundColor Yellow
            Write-Host '  Then re-run this script.' -ForegroundColor Yellow
            return $false
        }
        Write-Ok 'winget installed successfully'
        Update-SessionPath
    } else {
        Write-Ok 'winget is already installed'
    }

    # -------------------------------------------------------------------------
    # Step 2: Install prerequisites (Git, Python, mise, uv)
    # -------------------------------------------------------------------------
    if (-not (Initialize-Prerequisites)) { return $false }

    # -------------------------------------------------------------------------
    # Step 3: Shallow-clone the repository
    # -------------------------------------------------------------------------
    $repoDir = Sync-Repository
    if (-not $repoDir) { return $false }

    # -------------------------------------------------------------------------
    # Step 4: Chain into the full Windows 11 setup (debloat, packages, dotbot, WSL)
    # -------------------------------------------------------------------------
    $setupParams = @{}
    foreach ($key in $PSBoundParameters.Keys) { $setupParams[$key] = $PSBoundParameters[$key] }
    if ($WhatIfPreference) { $setupParams['WhatIf'] = $true }

    if (-not (Start-FullSetup -RepoDir $repoDir -SetupParameters $setupParams)) { return $false }

    Write-Host ''
    Write-Ok 'Setup Complete!'
    Write-Host ''
    Write-Host "  Repository: $repoDir" -ForegroundColor Cyan
    Write-Host '  Please restart your terminal or PowerShell session to load the new profile.' -ForegroundColor Cyan
    Write-Host '  Run Get-Help about_* or explore Scripts/ for available utilities.' -ForegroundColor Cyan
    Write-Host ''
    return $true
}

if ($MyInvocation.InvocationName -ne '.') {
    $result = Invoke-Bootstrap @PSBoundParameters
    if (-not $result) {
        # Only a file-based run reports through the exit code. When piped into iex, `exit` would
        # close the user's shell, so leave the session alone and let the messages above speak.
        if ($PSCommandPath) { exit 1 }
        Write-Warn 'Bootstrap failed. Fix the issue above and re-run.'
    }
}
