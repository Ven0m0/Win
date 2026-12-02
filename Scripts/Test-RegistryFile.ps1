#Requires -Version 5.1

<#
.SYNOPSIS
  Validates .reg files for syntax that regedit rejects and for repository policy violations.

.DESCRIPTION
  Parses each file the way regedit does rather than scanning it with regexes, and emits one
  object per finding. Syntax violations are always Severity Error. Policy rules restate
  AGENTS.md: a user-profile path in a key path is an Error, the same string in value data is a
  Warning (a Defender exclusion for a user path is legitimate data), and ControlSet001 is an
  Error because it breaks after a Last-Known-Good boot.

  -CrossFile compares every (key, value) pair across the supplied files and reports pairs
  written with different data. That is how contradictions between tweak files are found.
  Deliberate enable/disable pairs inside a toggles directory are not reported.

.PARAMETER Path
  One or more .reg files. Accepts pipeline input from Get-ChildItem.

.PARAMETER CrossFile
  After validating each file, compare values across all of them and report conflicts.

.PARAMETER Strict
  Report warnings as errors.

.EXAMPLE
  ./Scripts/Test-RegistryFile.ps1 -Path ./Scripts/reg/*.reg

.EXAMPLE
  $findings = Get-ChildItem -Recurse -Filter *.reg | ./Scripts/Test-RegistryFile.ps1 -CrossFile
  if ($findings | Where-Object -Property Severity -EQ 'Error') { exit 1 }

.OUTPUTS
  System.Management.Automation.PSCustomObject with File, Line, Severity, Rule, Message.

.NOTES
  Requires PowerShell 5.1. Keep this file ASCII: 5.1 reads BOM-less UTF-8 as ANSI.
#>
[CmdletBinding()]
[OutputType([pscustomobject])]
param (
  # Files to validate.
  [Parameter(Mandatory, ValueFromPipeline, ValueFromPipelineByPropertyName)]
  [Alias('FullName')]
  [string[]]$Path,

  # Compare (key, value) pairs across all files and report disagreements.
  [switch]$CrossFile,

  # Promote warnings to errors.
  [switch]$Strict
)

begin {
  # (key|name) -> list of writes, consumed by -CrossFile.
  $script:valueMap = @{}

  # Findings accumulate across the whole pipeline and are emitted once from end.
  $script:sink = [System.Collections.ArrayList]::new()

  $script:hiveNames = @(
    'HKEY_LOCAL_MACHINE'
    'HKEY_CURRENT_USER'
    'HKEY_CLASSES_ROOT'
    'HKEY_USERS'
    'HKEY_CURRENT_CONFIG'
  )
  $script:shortHives = @('HKLM', 'HKCU', 'HKCR', 'HKU', 'HKCC')

  function Add-RegFinding {
    <#
    .SYNOPSIS
      Writes one finding to the caller's collection.
    .DESCRIPTION
      Findings are collected rather than emitted directly so helpers can be called inside an
      assignment without losing them.
    #>
    [CmdletBinding()]
    param (
      [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.ArrayList]$Sink,
      [string]$File,
      [int]$Line,
      [ValidateSet('Error', 'Warning')][string]$Severity,
      [string]$Rule,
      [string]$Message
    )
    if ($Severity -eq 'Warning' -and $Strict) { $Severity = 'Error' }
    $finding = [pscustomobject]@{
      File     = $File
      Line     = $Line
      Severity = $Severity
      Rule     = $Rule
      Message  = $Message
    }
    $null = $Sink.Add($finding)
  }

  function Read-RegFileText {
    <#
    .SYNOPSIS
      Decodes a .reg file and flags encodings regedit mishandles.
    #>
    [CmdletBinding()]
    param ([string]$FullPath)

    $bytes = [System.IO.File]::ReadAllBytes($FullPath)

    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
      return [pscustomobject]@{
        Text = [System.Text.Encoding]::Unicode.GetString($bytes, 2, $bytes.Length - 2)
        Problem = $null
      }
    }
    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) {
      return [pscustomobject]@{
        Text = [System.Text.Encoding]::BigEndianUnicode.GetString($bytes, 2, $bytes.Length - 2)
        Problem = 'UTF-16BE. regedit reads only UTF-16LE or ANSI. Re-save as UTF-16LE.'
      }
    }
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
      return [pscustomobject]@{
        Text = [System.Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3)
        Problem = 'UTF-8 BOM. regedit mis-parses the header line. Re-save without a BOM.'
      }
    }

    # No BOM: a NUL in the head means UTF-16LE that lost its BOM.
    $probe = [Math]::Min($bytes.Length, 512)
    for ($k = 0; $k -lt $probe; $k++) {
      if ($bytes[$k] -eq 0) {
        return [pscustomobject]@{
          Text = [System.Text.Encoding]::Unicode.GetString($bytes)
          Problem = 'Looks like UTF-16LE without a BOM. regedit needs the BOM.'
        }
      }
    }

    [pscustomobject]@{
      Text = [System.Text.Encoding]::UTF8.GetString($bytes)
      Problem = $null
    }
  }

  function Test-RegValueData {
    <#
    .SYNOPSIS
      Validates the data half of a value line.
    .OUTPUTS
      'continue' when hex data ends with a backslash, otherwise 'done'.
    #>
    [CmdletBinding()]
    param (
      [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.ArrayList]$Sink,
      [string]$File,
      [int]$Line,
      [string]$Data
    )

    if ($Data -eq '-') { return 'done' }

    if ($Data -match '^dword:([0-9a-fA-F]*)$') {
      $digits = $Matches[1]
      if ($digits.Length -ne 8) {
        $splat = @{
          Sink = $Sink; File = $File; Line = $Line; Severity = 'Error'; Rule = 'dword-width'
          Message = "dword needs exactly 8 hex digits, found '$digits'."
        }
        Add-RegFinding @splat
      }
      return 'done'
    }
    if ($Data -like 'dword:*') {
      $splat = @{
        Sink = $Sink; File = $File; Line = $Line; Severity = 'Error'; Rule = 'value-type'
        Message = "Malformed dword data '$Data'. Expected dword:00000000."
      }
      Add-RegFinding @splat
      return 'done'
    }

    if ($Data -match '^hex(\([0-9a-fA-F]\))?:(.*)$') {
      $body = $Matches[2].TrimEnd()
      $continues = $body.EndsWith('\')
      if ($continues) {
        # A continued line closes with ",\" ; both the comma and the backslash are separators.
        $body = $body.Substring(0, $body.Length - 1).TrimEnd()
        if ($body.EndsWith(',')) { $body = $body.Substring(0, $body.Length - 1) }
      }
      $body = $body.Trim()
      if ($body -ne '' -and $body -notmatch '^[0-9a-fA-F]{1,2}(,[0-9a-fA-F]{1,2})*$') {
        $splat = @{
          Sink = $Sink; File = $File; Line = $Line; Severity = 'Error'; Rule = 'value-type'
          Message = "Malformed hex data '$body'. Expected comma-separated byte pairs."
        }
        Add-RegFinding @splat
      }
      if ($continues) { return 'continue' }
      return 'done'
    }

    if ($Data -match '^"(?:[^"\\]|\\.)*"$') {
      # A trailing \"\" is just an escaped quote next to the closing quote, which
      # is the normal way a value ends after an embedded "%1". Only a pair that
      # sits in the middle of the value is suspicious.
      if ($Data -match '\\"\\"(?!")') {
        $splat = @{
          Sink = $Sink; File = $File; Line = $Line; Severity = 'Warning'; Rule = 'doubled-quote'
          Message = 'Two escaped quotes in a row. Verify the embedded command line is balanced.'
        }
        Add-RegFinding @splat
      }
      return 'done'
    }

    if ([regex]::Matches($Data, '(?<!\\)"').Count % 2 -ne 0) {
      $splat = @{
        Sink = $Sink; File = $File; Line = $Line; Severity = 'Error'; Rule = 'unbalanced-quote'
        Message = "Odd number of unescaped quotes in '$Data'."
      }
      Add-RegFinding @splat
      return 'done'
    }

    $splat = @{
      Sink = $Sink; File = $File; Line = $Line; Severity = 'Error'; Rule = 'value-type'
      Message = "Unknown data type in '$Data'. Use a quoted string, dword:, hex:, or -."
    }
    Add-RegFinding @splat
    'done'
  }

  function Test-RegFileEntry {
    <#
    .SYNOPSIS
      Validates one file and adds its findings to the sink.
    #>
    [CmdletBinding()]
    param (
      [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.ArrayList]$Sink,
      [string]$File,
      [string]$FullPath
    )

    $decoded = Read-RegFileText -FullPath $FullPath
    if ($decoded.Problem) {
      $splat = @{
        Sink = $Sink; File = $File; Line = 1; Severity = 'Error'; Rule = 'encoding'
        Message = $decoded.Problem
      }
      Add-RegFinding @splat
    }

    $lines = @($decoded.Text -replace "`r", '' -split "`n")
    if ($lines.Count -eq 0) {
      $splat = @{
        Sink = $Sink; File = $File; Line = 1; Severity = 'Error'; Rule = 'header'
        Message = 'File is empty.'
      }
      Add-RegFinding @splat
      return
    }

    if ($lines[0] -ne 'Windows Registry Editor Version 5.00') {
      if ($lines[0] -eq 'REGEDIT4') {
        $splat = @{
          Sink = $Sink; File = $File; Line = 1; Severity = 'Warning'; Rule = 'header'
          Message = 'REGEDIT4 is a legacy header. regedit accepts it, but 5.00 is expected.'
        }
      } else {
        $splat = @{
          Sink = $Sink; File = $File; Line = 1; Severity = 'Error'; Rule = 'header'
          Message = "Line 1 must be exactly 'Windows Registry Editor Version 5.00', found '$($lines[0])'."
        }
      }
      Add-RegFinding @splat
    }

    $section = $null
    $sectionLine = 0
    $sectionHasValues = $true
    $sectionIsDelete = $false
    $inHexContinuation = $false

    for ($i = 1; $i -lt $lines.Count; $i++) {
      $raw = $lines[$i]
      $lineNo = $i + 1
      $trimmed = $raw.Trim()

      if ($trimmed -ne '' -and $raw -ne $raw.TrimEnd()) {
        $splat = @{
          Sink = $Sink; File = $File; Line = $lineNo; Severity = 'Warning'
          Rule = 'trailing-whitespace'; Message = 'Trailing whitespace.'
        }
        Add-RegFinding @splat
      }
      if ($trimmed -eq '' -or $trimmed.StartsWith(';')) {
        $inHexContinuation = $false
        continue
      }

      if ($inHexContinuation) {
        if ($trimmed -notmatch '^[0-9a-fA-F]{1,2}(,[0-9a-fA-F]{1,2})*,?\\?$') {
          $splat = @{
            Sink = $Sink; File = $File; Line = $lineNo; Severity = 'Error'
            Rule = 'hex-continuation'
            Message = "Hex continuation line must hold only byte pairs, found '$trimmed'."
          }
          Add-RegFinding @splat
        }
        $inHexContinuation = $trimmed.EndsWith('\')
        continue
      }

      if ($trimmed.StartsWith('[')) {
        $closing = $section -ne $null -and -not $sectionHasValues -and -not $sectionIsDelete
        if ($closing) {
          $splat = @{
            Sink = $Sink; File = $File; Line = $sectionLine; Severity = 'Warning'
            Rule = 'empty-key-section'
            Message = "Section '$section' has no values. It only creates the key."
          }
          Add-RegFinding @splat
        }

        if ($trimmed -notmatch '^\[(-?)(.+)\]$') {
          $splat = @{
            Sink = $Sink; File = $File; Line = $lineNo; Severity = 'Error'
            Rule = 'section-malformed'
            Message = "Section line must be [key] or [-key], found '$trimmed'."
          }
          Add-RegFinding @splat
          $section = $null
          continue
        }

        $sectionIsDelete = $Matches[1] -eq '-'
        $section = $Matches[2]
        $sectionLine = $lineNo
        $sectionHasValues = $false

        $hive = ($section -split '\\')[0]
        if ($script:shortHives -contains $hive) {
          $splat = @{
            Sink = $Sink; File = $File; Line = $lineNo; Severity = 'Error'
            Rule = 'hive-shorthand'
            Message = "'$hive' is not valid in a .reg file. Spell the hive out, such as HKEY_LOCAL_MACHINE."
          }
          Add-RegFinding @splat
        } elseif ($script:hiveNames -notcontains $hive) {
          $splat = @{
            Sink = $Sink; File = $File; Line = $lineNo; Severity = 'Error'
            Rule = 'hive-unknown'
            Message = "'$hive' is not a registry hive."
          }
          Add-RegFinding @splat
        }

        if ($section -match '\\ControlSet\d{3}\\') {
          $splat = @{
            Sink = $Sink; File = $File; Line = $lineNo; Severity = 'Error'
            Rule = 'control-set'
            Message = 'ControlSetNNN breaks after a Last-Known-Good boot. Use CurrentControlSet.'
          }
          Add-RegFinding @splat
        }
        if ($section -match '[A-Za-z]:\\Users\\') {
          $splat = @{
            Sink = $Sink; File = $File; Line = $lineNo; Severity = 'Error'
            Rule = 'hardcoded-user-path'
            Message = 'User-profile path in a key path. Resolve the executable at runtime instead.'
          }
          Add-RegFinding @splat
        }
        continue
      }

      if ($section -eq $null) {
        $splat = @{
          Sink = $Sink; File = $File; Line = $lineNo; Severity = 'Error'
          Rule = 'orphan-value'; Message = 'Value before any [section] header.'
        }
        Add-RegFinding @splat
        continue
      }
      $sectionHasValues = $true

      if ($trimmed -match '&(amp|lt|gt|quot|apos|#[0-9]+);') {
        $splat = @{
          Sink = $Sink; File = $File; Line = $lineNo; Severity = 'Error'
          Rule = 'html-entity'
          Message = "HTML entity '$($Matches[0])' found. This is corruption; use the literal character."
        }
        Add-RegFinding @splat
      }
      if ($trimmed -match '[\u2018\u2019\u201C\u201D\u2013\u2014]') {
        $splat = @{
          Sink = $Sink; File = $File; Line = $lineNo; Severity = 'Warning'
          Rule = 'control-chars'
          Message = 'Smart quote or dash found. Use plain ASCII quotes and hyphens.'
        }
        Add-RegFinding @splat
      }

      if ($trimmed -notmatch '^(@|"(?:[^"\\]|\\.)*")=(.*)$') {
        if ($trimmed -match '^(@|"(?:[^"\\]|\\.)*")\s+=') {
          $splat = @{
            Sink = $Sink; File = $File; Line = $lineNo; Severity = 'Error'
            Rule = 'space-before-value'
            Message = 'Whitespace before = makes the line invalid. Write name=data with no spaces.'
          }
          Add-RegFinding @splat
        } else {
          $splat = @{
            Sink = $Sink; File = $File; Line = $lineNo; Severity = 'Error'
            Rule = 'value-syntax'
            Message = "Expected @= or a quoted value name followed by =, found '$trimmed'."
          }
          Add-RegFinding @splat
        }
        continue
      }

      $valueName = $Matches[1]
      $data = $Matches[2]

      if ($data -match '^\s') {
        $splat = @{
          Sink = $Sink; File = $File; Line = $lineNo; Severity = 'Error'
          Rule = 'space-before-value'
          Message = 'Whitespace after = makes the line invalid. Write name=data with no spaces.'
        }
        Add-RegFinding @splat
        $data = $data.TrimStart()
      }

      if ($data -match '[A-Za-z]:\\Users\\') {
        $splat = @{
          Sink = $Sink; File = $File; Line = $lineNo; Severity = 'Warning'
          Rule = 'hardcoded-user-path'
          Message = 'User-profile path in value data. Confirm this is intended data, not a machine leftover.'
        }
        Add-RegFinding @splat
      }

      $state = Test-RegValueData -Sink $Sink -File $File -Line $lineNo -Data $data
      if ($state -eq 'continue') { $inHexContinuation = $true }

      # Files under a legacy/ folder are reference material that is never applied
      # to a machine, so they must not take part in cross-file ownership checks.
      $isLegacyReference = $File -match '[\\/]legacy[\\/]'
      if ($data -ne '-' -and -not $isLegacyReference) {
        $mapKey = "$section|$valueName"
        if (-not $script:valueMap.ContainsKey($mapKey)) {
          $script:valueMap[$mapKey] = [System.Collections.ArrayList]::new()
        }
        $entry = [pscustomobject]@{ File = $File; Line = $lineNo; Data = $data }
        $null = $script:valueMap[$mapKey].Add($entry)
      }
    }

    if ($section -ne $null -and -not $sectionHasValues -and -not $sectionIsDelete) {
      $splat = @{
        Sink = $Sink; File = $File; Line = $sectionLine; Severity = 'Warning'
        Rule = 'empty-key-section'
        Message = "Section '$section' has no values. It only creates the key."
      }
      Add-RegFinding @splat
    }
  }
}

process {
  foreach ($candidate in $Path) {
    if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
    if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
      $splat = @{
        Sink = $script:sink; File = $candidate; Line = 0; Severity = 'Error'
        Rule = 'file-missing'; Message = 'File not found.'
      }
      Add-RegFinding @splat
      continue
    }
    $full = [System.IO.Path]::GetFullPath($candidate)
    Test-RegFileEntry -Sink $script:sink -File $candidate -FullPath $full
  }
}

end {
  if ($CrossFile) {
    foreach ($mapKey in ($script:valueMap.Keys | Sort-Object)) {
      $writes = $script:valueMap[$mapKey]
      $distinct = @($writes | Select-Object -ExpandProperty Data | Sort-Object -Unique)
      if ($distinct.Count -lt 2) { continue }

      # A toggles directory holds deliberate opposites: enable-x sets a value, disable-x clears it.
      if ($writes.Count -eq 2) {
        $names = @(
          [System.IO.Path]::GetFileNameWithoutExtension($writes[0].File)
          [System.IO.Path]::GetFileNameWithoutExtension($writes[1].File)
        )
        $enableName = @($names | Where-Object { $_ -like 'enable-*' })
        $disableName = @($names | Where-Object { $_ -like 'disable-*' })
        if ($enableName.Count -eq 1 -and $disableName.Count -eq 1) {
          $stemA = $enableName[0] -replace '^enable-', ''
          $stemB = $disableName[0] -replace '^disable-', ''
          if ($stemA -eq $stemB) { continue }
        }
      }

      $where = ($writes | ForEach-Object { "$($_.File):$($_.Line)" }) -join ', '
      $parts = $mapKey -split '\|', 2
      $splat = @{
        Sink = $sink; File = $writes[0].File; Line = $writes[0].Line; Severity = 'Warning'
        Rule = 'cross-file-conflict'
        Message = "Value '$($parts[1])' under '$($parts[0])' is written as $($distinct -join ' | ') by $where."
      }
      Add-RegFinding @splat
    }
  }

  $script:sink
}
