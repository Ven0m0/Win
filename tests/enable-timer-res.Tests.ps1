#Requires -Version 5.1

BeforeDiscovery {
    # Must live here so -Skip: expressions can evaluate it during discovery.
    $IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )
}

BeforeAll {
    Import-Module Pester -MinimumVersion 5.0

    # Dot-source once: the script's dot-source guard skips MAIN EXECUTION,
    # so only functions (and Common.ps1 helpers) are defined.
    . "$PSScriptRoot/../Scripts/enable-timer-res.ps1"

    # ScheduledTasks cmdlets are CDXML and cannot be Pester-mocked (their
    # generated proxies reference dynamic types that fail to parse).
    # Shadow them with plain functions, which Mock can then replace.
    function Get-ScheduledTask { $null }
    function Register-ScheduledTask { }
    function Unregister-ScheduledTask { }
    function Start-ScheduledTask { }
    function New-ScheduledTaskAction { [PSCustomObject]@{} }
    function New-ScheduledTaskTrigger { [PSCustomObject]@{} }
    function New-ScheduledTaskSettingsSet { [PSCustomObject]@{} }
    function New-ScheduledTaskPrincipal { [PSCustomObject]@{} }
}

Describe "enable-timer-res.ps1" {
    BeforeAll {
        # Mocks for all system-mutating operations. Write-StatusMessage emits
        # through Common.ps1's Write-ColorOutput, so assertions target that,
        # not Write-Host (a Write-Host mock never sees those calls).
        Mock Set-ItemProperty { }
        Mock Get-ScheduledTask { $null }
        Mock Register-ScheduledTask { }
        Mock Unregister-ScheduledTask { }
        Mock Start-ScheduledTask { }
        Mock Start-Process { [PSCustomObject]@{ Id = 9999 } }
        Mock Get-Process { $null }
        Mock Write-Host { }
        Mock Write-ColorOutput { }
        Mock Get-FileFromWeb { }
    }

    Context "Set-GlobalTimerResolutionKey" {
        BeforeAll {
            Mock New-RestorePoint { }
            Mock Set-RegistryValue { }
        }

        It "Skips the registry write below Windows 11 (build 19045)" {
            Mock Get-OSBuild { 19045 }

            Set-GlobalTimerResolutionKey

            Should -Invoke Set-RegistryValue -Times 0 -Exactly
            Should -Invoke Write-ColorOutput -ParameterFilter { $Object -like '*ignored before Windows 11*' }
        }

        It "Writes the key on Windows 11 (build 22631)" {
            Mock Get-OSBuild { 22631 }

            Set-GlobalTimerResolutionKey

            Should -Invoke Set-RegistryValue -Times 1 -Exactly -ParameterFilter {
                $Name -eq 'GlobalTimerResolutionRequests' -and $Data -eq '1'
            }
        }
    }

    Context "Write-StatusMessage" -Skip:(-not $IsAdmin) {
        It "Calls Write-ColorOutput with the message text" {
            Write-StatusMessage "test message" "Info"
            Should -Invoke Write-ColorOutput -ParameterFilter { $Object -match 'test message' } -Scope It
        }

        It "Formats Info status with [INFO] prefix" {
            Write-StatusMessage "info test" "Info"
            Should -Invoke Write-ColorOutput -ParameterFilter { $Object -match '\[INFO\]' } -Scope It
        }

        It "Formats Success status with [OK] prefix" {
            Write-StatusMessage "ok test" "Success"
            Should -Invoke Write-ColorOutput -ParameterFilter { $Object -match '\[OK\]' } -Scope It
        }

        It "Formats Error status with [ERROR] prefix" {
            Write-StatusMessage "error test" "Error"
            Should -Invoke Write-ColorOutput -ParameterFilter { $Object -match '\[ERROR\]' } -Scope It
        }
    }

    Context "Get-TimerResolutionExe — file already present" -Skip:(-not $IsAdmin) {
        It "Returns true and skips download when exe exists" {
            Mock Test-Path { $true } -ParameterFilter { $Path -like '*SetTimerResolution.exe' }
            $result = Get-TimerResolutionExe
            $result | Should -BeTrue
            Should -Not -Invoke Get-FileFromWeb
        }
    }

    Context "Get-TimerResolutionExe — file missing" -Skip:(-not $IsAdmin) {
        It "Calls Get-FileFromWeb when exe is not present" {
            Mock Test-Path { $false } -ParameterFilter { $Path -like '*SetTimerResolution.exe' }
            Mock Get-FileFromWeb {
                # Simulate successful download by making file appear
                Mock Test-Path { $true } -ParameterFilter { $Path -like '*SetTimerResolution.exe' }
            }
            $result = Get-TimerResolutionExe
            Should -Invoke Get-FileFromWeb -Times 1 -Scope It
            $result | Should -BeTrue
        }

        It "Returns false when download fails" {
            Mock Test-Path { $false }
            Mock Get-FileFromWeb { throw 'network error' }
            $result = Get-TimerResolutionExe
            $result | Should -BeFalse
        }
    }

    Context "Set-TimerResolutionTask — task does not exist" -Skip:(-not $IsAdmin) {
        It "Registers the scheduled task when it is absent" {
            Mock Get-ScheduledTask { $null }
            Mock Register-ScheduledTask { [PSCustomObject]@{ TaskName = 'SetTimerResolution-AutoStart' } }
            $result = Set-TimerResolutionTask
            $result | Should -BeTrue
            Should -Invoke Register-ScheduledTask -Times 1 -Scope It
        }
    }

    Context "Set-TimerResolutionTask — task already exists, no -Force" -Skip:(-not $IsAdmin) {
        It "Skips re-registration when task exists and -Force is not set" {
            Mock Get-ScheduledTask { [PSCustomObject]@{ TaskName = 'SetTimerResolution-AutoStart' } }
            $result = Set-TimerResolutionTask
            $result | Should -BeTrue
            Should -Not -Invoke Register-ScheduledTask
        }
    }

    Context "Get-TimerResolutionStatus" -Skip:(-not $IsAdmin) {
        It "Reports scheduled task state when task exists" {
            Mock Get-ScheduledTask { [PSCustomObject]@{ TaskName = 'SetTimerResolution-AutoStart'; State = 'Ready' } }
            Mock Get-Process { $null }
            Mock Get-ItemProperty { $null }
            Get-TimerResolutionStatus
            Should -Invoke Write-ColorOutput -ParameterFilter { $Object -match 'EXISTS' } -Scope It
        }

        It "Reports task not found when task is absent" {
            Mock Get-ScheduledTask { $null }
            Mock Get-Process { $null }
            Mock Get-ItemProperty { $null }
            Get-TimerResolutionStatus
            Should -Invoke Write-ColorOutput -ParameterFilter { $Object -match 'NOT FOUND' } -Scope It
        }
    }
}
