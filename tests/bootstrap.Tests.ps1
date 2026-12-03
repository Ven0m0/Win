#Requires -Version 5.1

# Clean-install coverage for bootstrap.ps1. The repo is cloned into a fake %USERPROFILE%, winget/git are
# stubs, and the cloned Setup-Win11.ps1 is a generated stub that records what it received and exits.
BeforeAll {
  Import-Module Pester -MinimumVersion 5.0
  . "$PSScriptRoot/../bootstrap.ps1"

  # External tools are replaced by stubs so Pester can mock them; nothing real is ever invoked.
  function git { param([Parameter(ValueFromRemainingArguments)]$Rest) }
  function winget { param([Parameter(ValueFromRemainingArguments)]$Rest) }
  function Add-AppxPackage { param($Path) }
}

Describe "Invoke-Bootstrap" {
  BeforeAll {
    $script:OriginalUserProfile = $env:USERPROFILE
    $script:IsElevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
      [Security.Principal.WindowsBuiltInRole]::Administrator)
  }

  BeforeEach {
    # A non-elevated run hands off to Start-Process before doing any work.
    if (-not $script:IsElevated) {
      Set-ItResult -Skipped -Because 'bootstrap self-elevates, so the chain only runs in an elevated session'
      return
    }
    $global:LASTEXITCODE = 0
    $bootstrap = @{
      Present     = [System.Collections.Generic.List[string]]::new()
      FailIds     = [System.Collections.Generic.List[string]]::new()
      WingetCalls = [System.Collections.Generic.List[string]]::new()
      GitCalls    = [System.Collections.Generic.List[string]]::new()
      SetupLog    = Join-Path $TestDrive 'setup-params.log'
      HasDigest   = $true
    }

    $env:USERPROFILE = Join-Path $TestDrive ('user-' + [guid]::NewGuid().ToString('N'))
    $env:BOOTSTRAP_TEST_LOG = $bootstrap.SetupLog
    $env:BOOTSTRAP_TEST_EXIT = '0'

    Mock Update-SessionPath { }
    Mock Start-Process { }
    Mock Write-Host { }
    Mock Get-Command {
      if ($bootstrap.Present.Contains($Name)) {
        [pscustomobject]@{ Name = $Name; Source = (Join-Path $TestDrive "$Name.exe") }
      }
    } -ParameterFilter { $Name -in @('winget', 'git', 'pwsh', 'python', 'mise', 'uv') }

    Mock winget {
      $bootstrap.WingetCalls.Add(($Rest -join ' '))
      $idIndex = [array]::IndexOf(@($Rest), '--id')
      $id = if ($idIndex -ge 0) { @($Rest)[$idIndex + 1] } else { '' }
      if ($bootstrap.FailIds.Contains($id)) {
        $global:LASTEXITCODE = 1
        return
      }
      $commandForId = @{
        'Git.Git'            = 'git'
        'Python.Python.3.14' = 'python'
        'jdx.mise'           = 'mise'
        'astral-sh.uv'       = 'uv'
      }
      if ($commandForId.ContainsKey($id) -and -not $bootstrap.Present.Contains($commandForId[$id])) {
        $bootstrap.Present.Add($commandForId[$id])
      }
      $global:LASTEXITCODE = 0
    }

    Mock git {
      $bootstrap.GitCalls.Add(($Rest -join ' '))
      if ($Rest[0] -eq 'clone') {
        $scriptDir = Join-Path -Path $Rest[-1] -ChildPath 'Scripts'
        $null = New-Item -ItemType Directory -Path $scriptDir -Force
        # Records the forwarded parameters, then exits with the code the test asked for.
        $stub = @'
param(
  [switch]$Unattended,
  [switch]$Force,
  [switch]$SkipWingetTools,
  [switch]$SkipWSL,
  [switch]$SkipPackages,
  [switch]$SkipDebloat
)
Add-Content -LiteralPath $env:BOOTSTRAP_TEST_LOG -Value (@($PSBoundParameters.Keys) -join ',')
exit [int]$env:BOOTSTRAP_TEST_EXIT
'@
        Set-Content -LiteralPath (Join-Path $scriptDir 'Setup-Win11.ps1') -Value $stub
      }
      $global:LASTEXITCODE = 0
    }

    # winget installation path (only reached when winget is missing)
    Mock Invoke-RestMethod {
      $digest = if ($bootstrap.HasDigest) { 'sha256:' + ('a' * 64) } else { '' }
      [pscustomobject]@{
        assets = @([pscustomobject]@{
            browser_download_url = 'https://example.invalid/winget.msixbundle'
            digest               = $digest
            name                 = 'winget.msixbundle'
          })
      }
    }
    Mock Invoke-WebRequest { Set-Content -LiteralPath $OutFile -Value 'stub' }
    Mock Get-FileHash { [pscustomobject]@{ Hash = ('a' * 64) } }
    Mock Add-AppxPackage { }
  }

  AfterEach {
    $env:USERPROFILE = $script:OriginalUserProfile
    Remove-Item Env:BOOTSTRAP_TEST_LOG -ErrorAction SilentlyContinue
    Remove-Item Env:BOOTSTRAP_TEST_EXIT -ErrorAction SilentlyContinue
  }

  Context "Bare machine with winget present" {
    It "installs all four prerequisites, clones, then forwards the switches" {
      $bootstrap.Present.Add('winget')

      $result = Invoke-Bootstrap -Unattended -SkipPackages

      $result | Should -BeTrue
      $bootstrap.WingetCalls | Should -HaveCount 4
      $bootstrap.WingetCalls[0] | Should -Match 'Git\.Git'
      $bootstrap.WingetCalls[1] | Should -Match 'Python\.Python\.3\.14'
      $bootstrap.WingetCalls[2] | Should -Match 'jdx\.mise'
      $bootstrap.WingetCalls[3] | Should -Match 'astral-sh\.uv'

      $clone = @($bootstrap.GitCalls | Where-Object { $_ -like 'clone *' })
      $clone | Should -HaveCount 1
      $clone[0] | Should -Match '--depth 1'
      $clone[0] | Should -Match 'github\.com/Ven0m0/Win\.git'

      $bootstrap.SetupLog | Should -Exist
      $forwarded = @((Get-Content -LiteralPath $bootstrap.SetupLog -Raw).Trim() -split ',' | Sort-Object)
      $forwarded | Should -Be @('SkipPackages', 'Unattended')
      Join-Path $env:USERPROFILE 'project\Win\Scripts\Setup-Win11.ps1' | Should -Exist
    }

    It "returns false when the full setup reports failure" {
      $bootstrap.Present.Add('winget')
      $env:BOOTSTRAP_TEST_EXIT = '1'

      $result = Invoke-Bootstrap -SkipPackages

      $result | Should -BeFalse
      Should -Invoke Write-Host -ParameterFilter { $Object -like '*Windows 11 setup reported failure*' }
      Should -Invoke git -ParameterFilter { $Rest -contains 'clone' }
    }

    It "returns false before cloning when Git cannot be installed" {
      $bootstrap.Present.Add('winget')
      $bootstrap.FailIds.Add('Git.Git')

      $result = Invoke-Bootstrap -SkipPackages

      $result | Should -BeFalse
      Should -Invoke git -Times 0 -Exactly
      Should -Invoke Write-Host -ParameterFilter { $Object -like '*Git is required*' }
    }
  }

  Context "Bare machine without winget" {
    It "installs winget from the verified release package, then continues" {
      $result = Invoke-Bootstrap -SkipPackages

      $result | Should -BeTrue
      Should -Invoke Add-AppxPackage -Times 1 -Exactly
      $bootstrap.WingetCalls | Should -HaveCount 4
    }

    It "refuses a release package with no published sha256 digest" {
      $bootstrap.HasDigest = $false

      $result = Invoke-Bootstrap -SkipPackages

      $result | Should -BeFalse
      Should -Invoke Add-AppxPackage -Times 0 -Exactly
      Should -Invoke Write-Host -ParameterFilter { $Object -like '*Failed to install winget*' }
    }
  }
}

Describe "Add-GitToPath" {
  BeforeAll {
    $script:OriginalPath = $env:PATH
    $script:OriginalProgramFiles = $env:ProgramFiles
  }

  AfterEach {
    $env:PATH = $script:OriginalPath
    $env:ProgramFiles = $script:OriginalProgramFiles
  }

  It "prepends the default Git install directory when git is not on PATH" {
    $env:ProgramFiles = Join-Path $TestDrive 'ProgramFiles'
    $gitDir = Join-Path $env:ProgramFiles 'Git\cmd'
    $null = New-Item -ItemType Directory -Path $gitDir -Force
    Set-Content -LiteralPath (Join-Path $gitDir 'git.exe') -Value 'stub'
    Mock Get-Command { $null } -ParameterFilter { $Name -eq 'git' }

    Add-GitToPath | Should -BeTrue
    $env:PATH | Should -Match ([regex]::Escape($gitDir))
  }
}

Describe "Scoop installer pin" {
  It "pins an immutable commit URL instead of the get.scoop.sh redirect" {
    $text = Get-Content -Raw -Path (Join-Path $PSScriptRoot '..\Scripts\Install-Packages.ps1')

    [regex]::IsMatch($text, '\$scoopInstallerCommit = ''[0-9a-f]{40}''') | Should -BeTrue
    [regex]::IsMatch($text, 'raw\.githubusercontent\.com/ScoopInstaller/Install/') | Should -BeTrue
    [regex]::IsMatch($text, '\$ScoopInstallerUrl') | Should -BeTrue
    $text.Contains("-Uri 'https://get.scoop.sh'") | Should -BeFalse
  }

  It "pins 64-hex hashes for both elevated installers" {
    $text = Get-Content -Raw -Path (Join-Path $PSScriptRoot '..\Scripts\Install-Packages.ps1')

    [regex]::IsMatch($text, '\$ChocoInstallerSha256 = ''[0-9a-f]{64}''') | Should -BeTrue
    [regex]::IsMatch($text, '\$ScoopInstallerSha256 = ''[0-9a-f]{64}''') | Should -BeTrue
  }
}
