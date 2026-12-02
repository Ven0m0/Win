#Requires -Version 5.1

BeforeAll {
  Import-Module Pester -MinimumVersion 5.0

  $script:validator = Join-Path -Path $PSScriptRoot -ChildPath '../Scripts/Test-RegistryFile.ps1'
  $script:header = 'Windows Registry Editor Version 5.00'

  $script:repoRoot = Split-Path -Path $PSScriptRoot -Parent
  $script:repoFiles = @(
    Get-ChildItem -Path (Join-Path $script:repoRoot 'Scripts/reg') -Recurse -Filter '*.reg' -File
    Get-ChildItem -Path (Join-Path $script:repoRoot 'user/.dotfiles/config/nvidia') -Recurse -Filter '*.reg' -File
  )

  # Writes a fixture with deterministic encoding. ASCII-only bodies unless a test needs otherwise.
  function New-RegFixture {
    param (
      [Parameter(Mandatory)][string]$Root,
      [Parameter(Mandatory)][string]$Name,
      [Parameter(Mandatory)][AllowEmptyString()][string[]]$Lines,
      [ValidateSet('Utf8', 'Utf8Bom', 'Utf16')][string]$Encoding = 'Utf8'
    )
    $path = Join-Path -Path $Root -ChildPath $Name
    $text = ($Lines -join "`r`n") + "`r`n"
    $noBom = [System.Text.UTF8Encoding]::new($false)
    switch ($Encoding) {
      'Utf8' { $bytes = $noBom.GetBytes($text) }
      'Utf8Bom' { $bytes = [byte[]](0xEF, 0xBB, 0xBF) + $noBom.GetBytes($text) }
      'Utf16' { $bytes = [byte[]](0xFF, 0xFE) + [System.Text.Encoding]::Unicode.GetBytes($text) }
    }
    [System.IO.File]::WriteAllBytes($path, $bytes)
    $path
  }
}

Describe 'Test-RegistryFile' {
  Context 'valid input' {
    It 'accepts a well formed file' {
      $path = New-RegFixture -Root $TestDrive -Name 'ok.reg' -Lines @(
        $script:header
        ''
        '[HKEY_CURRENT_USER\Software\Test]'
        '"Number"=dword:0000002a'
        '"Text"="hello"'
        '"Multi"=hex(7):61,00,00,00,00,00'
        ''
        '[HKEY_CURRENT_USER\Software\Test\Gone]'
      )
      $result = & $script:validator -Path $path
      @($result | Where-Object -Property Severity -EQ 'Error').Count | Should -Be 0
    }

    It 'accepts UTF-16LE with a BOM' {
      $path = New-RegFixture -Root $TestDrive -Name 'utf16.reg' -Encoding 'Utf16' -Lines @(
        $script:header
        ''
        '[HKEY_CURRENT_USER\Software\Test]'
        '"Number"=dword:00000001'
      )
      $result = & $script:validator -Path $path
      @($result | Where-Object -Property Rule -EQ 'encoding').Count | Should -Be 0
      @($result | Where-Object -Property Severity -EQ 'Error').Count | Should -Be 0
    }

    It 'accepts a deleting section' {
      $path = New-RegFixture -Root $TestDrive -Name 'delete.reg' -Lines @(
        $script:header
        ''
        '[-HKEY_CURRENT_USER\Software\Test\Gone]'
      )
      $result = & $script:validator -Path $path
      @($result).Count | Should -Be 0
    }

    It 'accepts deleted values' {
      $path = New-RegFixture -Root $TestDrive -Name 'delvalue.reg' -Lines @(
        $script:header
        ''
        '[HKEY_CURRENT_USER\Software\Test]'
        '"Gone"=-'
        '@=-'
      )
      $result = & $script:validator -Path $path
      @($result).Count | Should -Be 0
    }
  }

  Context 'header and encoding' {
    It 'rejects a missing header' {
      $path = New-RegFixture -Root $TestDrive -Name 'noheader.reg' -Lines @(
        '[HKEY_CURRENT_USER\Software\Test]'
      )
      $result = & $script:validator -Path $path
      @($result.Rule) | Should -Contain 'header'
    }

    It 'rejects a UTF-8 BOM' {
      $path = New-RegFixture -Root $TestDrive -Name 'bom.reg' -Encoding 'Utf8Bom' -Lines @(
        $script:header
      )
      $result = & $script:validator -Path $path
      @($result.Rule) | Should -Contain 'encoding'
    }
  }

  Context 'section lines' {
    It 'rejects a hive shorthand' {
      $path = New-RegFixture -Root $TestDrive -Name 'shorthand.reg' -Lines @(
        $script:header
        ''
        '[HKLM\SOFTWARE\Test]'
        '"A"=dword:00000001'
      )
      $result = & $script:validator -Path $path
      @($result.Rule) | Should -Contain 'hive-shorthand'
    }

    It 'rejects ControlSet001' {
      $path = New-RegFixture -Root $TestDrive -Name 'controlset.reg' -Lines @(
        $script:header
        ''
        '[HKEY_LOCAL_MACHINE\SYSTEM\ControlSet001\Services\Example]'
        '"Start"=dword:00000004'
      )
      $result = & $script:validator -Path $path
      @($result.Rule) | Should -Contain 'control-set'
    }

    It 'rejects a user profile path in a key' {
      $path = New-RegFixture -Root $TestDrive -Name 'userpath.reg' -Lines @(
        $script:header
        ''
        '[HKEY_LOCAL_MACHINE\SOFTWARE\Test\C:\Users\someone\app.exe]'
        '"A"=dword:00000001'
      )
      $result = & $script:validator -Path $path
      @($result.Rule) | Should -Contain 'hardcoded-user-path'
    }

    It 'only warns about a user profile path in value data' {
      $path = New-RegFixture -Root $TestDrive -Name 'userdata.reg' -Lines @(
        $script:header
        ''
        '[HKEY_LOCAL_MACHINE\SOFTWARE\Test]'
        '"Exclusion"="C:\Users\someone\bin\tool.exe"'
      )
      $result = & $script:validator -Path $path
      $match = @($result | Where-Object -Property Rule -EQ 'hardcoded-user-path')
      $match.Count | Should -Be 1
      $match[0].Severity | Should -Be 'Warning'
    }

    It 'warns about a section with no values' {
      $path = New-RegFixture -Root $TestDrive -Name 'emptysection.reg' -Lines @(
        $script:header
        ''
        '[HKEY_CLASSES_ROOT\ms-gamebar\shell\open\command]'
        ''
        '[HKEY_CLASSES_ROOT\ms-gamebar]'
        '"URL Protocol"=""'
      )
      $result = & $script:validator -Path $path
      @($result.Rule) | Should -Contain 'empty-key-section'
    }
  }

  Context 'value lines' {
    It 'rejects whitespace after the equals sign' {
      $path = New-RegFixture -Root $TestDrive -Name 'spaceafter.reg' -Lines @(
        $script:header
        ''
        '[HKEY_CURRENT_USER\Software\Test]'
        '"IsolatedCommand"= "powershell -Command foo"'
      )
      $result = & $script:validator -Path $path
      @($result.Rule) | Should -Contain 'space-before-value'
    }

    It 'rejects whitespace before the equals sign' {
      $path = New-RegFixture -Root $TestDrive -Name 'spacebefore.reg' -Lines @(
        $script:header
        ''
        '[HKEY_CURRENT_USER\Software\Test]'
        '"Value" = dword:00000001'
      )
      $result = & $script:validator -Path $path
      @($result.Rule) | Should -Contain 'space-before-value'
    }

    It 'rejects an HTML entity' {
      $path = New-RegFixture -Root $TestDrive -Name 'entity.reg' -Lines @(
        $script:header
        ''
        '[HKEY_CURRENT_USER\Software\Test]'
        '"Command"="pushd %V &amp;&amp; powershell"'
      )
      $result = & $script:validator -Path $path
      @($result.Rule) | Should -Contain 'html-entity'
    }

    It 'rejects unbalanced quotes' {
      $path = New-RegFixture -Root $TestDrive -Name 'quotes.reg' -Lines @(
        $script:header
        ''
        '[HKEY_CURRENT_USER\Software\Test]'
        '"Command"="pwsh.exe -Command "unbalanced"'
      )
      $result = & $script:validator -Path $path
      @($result.Rule) | Should -Contain 'unbalanced-quote'
    }

    It 'rejects an unknown data type' {
      $path = New-RegFixture -Root $TestDrive -Name 'type.reg' -Lines @(
        $script:header
        ''
        '[HKEY_CURRENT_USER\Software\Test]'
        '"Value"=string:foo'
      )
      $result = & $script:validator -Path $path
      @($result.Rule) | Should -Contain 'value-type'
    }

    It 'rejects a dword that is not eight digits' {
      $path = New-RegFixture -Root $TestDrive -Name 'dword.reg' -Lines @(
        $script:header
        ''
        '[HKEY_CURRENT_USER\Software\Test]'
        '"Value"=dword:1'
      )
      $result = & $script:validator -Path $path
      @($result.Rule) | Should -Contain 'dword-width'
    }

    It 'rejects a value before any section' {
      $path = New-RegFixture -Root $TestDrive -Name 'orphan.reg' -Lines @(
        $script:header
        ''
        '"Value"=dword:00000001'
      )
      $result = & $script:validator -Path $path
      @($result.Rule) | Should -Contain 'orphan-value'
    }

    It 'warns about a smart dash in a string' {
      $dash = [char]0x2013
      $path = New-RegFixture -Root $TestDrive -Name 'dash.reg' -Lines @(
        $script:header
        ''
        '[HKEY_CURRENT_USER\Software\Test]'
        "`"Value`"=`"a${dash}b`""
      )
      $result = & $script:validator -Path $path
      @($result.Rule) | Should -Contain 'control-chars'
    }
  }

  Context 'hex continuations' {
    It 'accepts a continued hex value' {
      $path = New-RegFixture -Root $TestDrive -Name 'hexok.reg' -Lines @(
        $script:header
        ''
        '[HKEY_CURRENT_USER\Software\Test]'
        '"Blob"=hex:22,22,22,02,\'
        '  00,00,00,00'
      )
      $result = & $script:validator -Path $path
      @($result | Where-Object -Property Severity -EQ 'Error').Count | Should -Be 0
    }

    It 'rejects a continuation line with non hex content' {
      $path = New-RegFixture -Root $TestDrive -Name 'hexbad.reg' -Lines @(
        $script:header
        ''
        '[HKEY_CURRENT_USER\Software\Test]'
        '"Blob"=hex:22,22,\'
        '  not hex'
      )
      $result = & $script:validator -Path $path
      @($result.Rule) | Should -Contain 'hex-continuation'
    }
  }

  Context 'strict mode' {
    It 'promotes warnings to errors' {
      $path = New-RegFixture -Root $TestDrive -Name 'strict.reg' -Lines @(
        $script:header
        ''
        '[HKEY_LOCAL_MACHINE\SOFTWARE\Test]'
        '"Exclusion"="C:\Users\someone\tool.exe"'
      )
      $result = & $script:validator -Path $path -Strict
      @($result | Where-Object -Property Rule -EQ 'hardcoded-user-path').Severity | Should -Be 'Error'
    }
  }

  Context 'cross file comparison' {
    It 'reports a value written differently by two files' {
      $first = New-RegFixture -Root $TestDrive -Name 'alpha.reg' -Lines @(
        $script:header
        ''
        '[HKEY_LOCAL_MACHINE\SOFTWARE\Test]'
        '"Mode"=dword:00000001'
      )
      $second = New-RegFixture -Root $TestDrive -Name 'beta.reg' -Lines @(
        $script:header
        ''
        '[HKEY_LOCAL_MACHINE\SOFTWARE\Test]'
        '"Mode"=dword:00000000'
      )
      $result = & $script:validator -Path @($first, $second) -CrossFile
      @($result.Rule) | Should -Contain 'cross-file-conflict'
    }

    It 'ignores a deliberate enable and disable pair' {
      $toggle = Join-Path -Path $TestDrive -ChildPath 'toggles'
      $null = New-Item -Path $toggle -ItemType Directory -Force
      $enable = New-RegFixture -Root $toggle -Name 'enable-nis.reg' -Lines @(
        $script:header
        ''
        '[HKEY_LOCAL_MACHINE\SOFTWARE\Test]'
        '"EnableGR535"=dword:00000001'
      )
      $disable = New-RegFixture -Root $toggle -Name 'disable-nis.reg' -Lines @(
        $script:header
        ''
        '[HKEY_LOCAL_MACHINE\SOFTWARE\Test]'
        '"EnableGR535"=dword:00000000'
      )
      $result = & $script:validator -Path @($enable, $disable) -CrossFile
      @($result.Rule) | Should -Not -Contain 'cross-file-conflict'
    }
  }

  Context 'repository files' {
    It 'has no syntax errors in tracked .reg files' {
      $result = & $script:validator -Path $script:repoFiles.FullName
      $errors = @($result | Where-Object -Property Severity -EQ 'Error')
      $detail = ($errors | ForEach-Object { "$($_.File):$($_.Line) [$($_.Rule)] $($_.Message)" }) -join "`n"
      if ($errors.Count -gt 0) { Write-Host $detail }
      $errors.Count | Should -Be 0
    }

    It 'does not write the same value with different data from different files' {
      $result = & $script:validator -Path $script:repoFiles.FullName -CrossFile
      $conflicts = @($result | Where-Object -Property Rule -EQ 'cross-file-conflict')
      $detail = ($conflicts | ForEach-Object { $_.Message }) -join "`n"
      if ($conflicts.Count -gt 0) { Write-Host $detail }
      $conflicts.Count | Should -Be 0
    }
  }
}
