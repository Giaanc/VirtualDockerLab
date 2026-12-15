<#
lang.tests.ps1 - Checks the translation tables in lang\ against the code. Reads files only.
  - Every text passed to T (PowerShell) or I18n.T (the panel) must be ONE literal string, because that is how the
    texts are found.
  - Every lang\<code>.json must be valid JSON, have an entry for every text the code uses and none for texts it no
    longer uses, keep the {0} placeholders of the English text (with their format, as in {0:N0}), and add no [ ] to a text of the panel (the panel
    would read them as markup).
  powershell -ExecutionPolicy Bypass -File .\tests\lang.tests.ps1
Exits with code 1 if any check fails.
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$script:failures = 0
function Check([string]$Name, [bool]$Condition) {
    if ($Condition) { Write-Host "  ok     $Name" -ForegroundColor Green }
    else { Write-Host "  FAIL   $Name" -ForegroundColor Red; $script:failures++ }
}
function Get-Placeholders([string]$Text) {
    return (([regex]::Matches($Text, '\{\d+(:[^{}]*)?\}') | ForEach-Object { $_.Value } | Sort-Object -Unique) -join ' ')
}
function Read-Table([string]$Path) {
    # Same two parsers as T: both keep keys that differ only in letter case apart.
    $json = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    if ($PSVersionTable.PSVersion.Major -ge 6) { return ($json | ConvertFrom-Json -AsHashtable) }
    Add-Type -AssemblyName System.Web.Extensions
    $serializer = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $serializer.MaxJsonLength = [int]::MaxValue
    return $serializer.DeserializeObject($json)
}

# ---------------------------------------------------------------- texts in the code
$scriptTexts = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
$panelTexts  = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
$notLiteral = @()
$scripts = Get-ChildItem -LiteralPath $root -Recurse -Filter *.ps1 |
    Where-Object { $_.FullName.Substring($root.Length) -notmatch '^\\(tests|bin|downloads|dev-tools|panel\\(app|bin|obj))\\' }
foreach ($file in $scripts) {
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
    foreach ($call in $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true)) {
        if ($call.GetCommandName() -cne 'T') { continue }
        $first = $null
        if ($call.CommandElements.Count -gt 1) { $first = $call.CommandElements[1] }
        if ($first -is [System.Management.Automation.Language.StringConstantExpressionAst] -and "$($first.StringConstantType)" -eq 'SingleQuoted') {
            [void]$scriptTexts.Add($first.Value)
        } else { $notLiteral += ('{0}:{1}' -f $file.Name, $call.Extent.StartLineNumber) }
    }
}
$panelFile = Join-Path $root 'panel\Program.cs'
$panelCode = [System.IO.File]::ReadAllText($panelFile, [System.Text.Encoding]::UTF8)
foreach ($m in [regex]::Matches($panelCode, 'I18n\.T\(\s*(?:"((?:[^"\\]|\\.)*)"\s*[,)])?')) {
    if ($m.Groups[1].Success) { [void]$panelTexts.Add([regex]::Unescape($m.Groups[1].Value)) }
    else {
        $line = ($panelCode.Substring(0, $m.Index) -split "`n").Count
        $notLiteral += ('Program.cs:{0}' -f $line)
    }
}
$allTexts = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
foreach ($t in $scriptTexts) { [void]$allTexts.Add($t) }
foreach ($t in $panelTexts)  { [void]$allTexts.Add($t) }

Check ("every text passed to T is one literal string (not literal: {0})" -f (($notLiteral | Select-Object -First 5) -join ', ')) ($notLiteral.Count -eq 0)
Check ("the code has texts to translate (scripts: {0}, panel: {1})" -f $scriptTexts.Count, $panelTexts.Count) ($scriptTexts.Count -gt 50 -and $panelTexts.Count -gt 50)
Check 'no English text has [ ] in the panel' (@($panelTexts | Where-Object { $_ -match '[\[\]]' }).Count -eq 0)

# ---------------------------------------------------------------- the tables
$tables = @(Get-ChildItem -LiteralPath (Join-Path $root 'lang') -Filter *.json | Sort-Object Name)
Check 'lang\ has translation tables' ($tables.Count -gt 0)
foreach ($file in $tables) {
    $name = $file.Name
    $table = $null
    try { $table = Read-Table $file.FullName } catch { }
    Check "${name}: is valid JSON" ($null -ne $table)
    if ($null -eq $table) { continue }
    $keys = @($table.Keys)
    $missing = @($allTexts | Where-Object { -not $table.ContainsKey($_) })
    $unused  = @($keys | Where-Object { -not $allTexts.Contains($_) })
    $empty   = @($keys | Where-Object { -not ($table[$_] -is [string]) -or $table[$_].Trim().Length -eq 0 })
    $holders = @($keys | Where-Object { $table[$_] -is [string] -and (Get-Placeholders $_) -cne (Get-Placeholders $table[$_]) })
    $markup  = @($panelTexts | Where-Object { $table.ContainsKey($_) -and "$($table[$_])" -match '[\[\]]' })
    $edges   = @($keys | Where-Object { $table[$_] -is [string] -and (($_ -match '^\s') -ne ($table[$_] -match '^\s') -or ($_ -match '\s$') -ne ($table[$_] -match '\s$')) })
    Check ("${name}: translates every text of the code (missing {0}: {1})" -f $missing.Count, (($missing | Select-Object -First 3) -join ' | ')) ($missing.Count -eq 0)
    Check ("${name}: has no entry the code does not use (unused {0}: {1})" -f $unused.Count, (($unused | Select-Object -First 3) -join ' | ')) ($unused.Count -eq 0)
    Check ("${name}: no translation is empty ({0})" -f (($empty | Select-Object -First 3) -join ' | ')) ($empty.Count -eq 0)
    Check ("${name}: keeps the placeholders of the English text ({0})" -f (($holders | Select-Object -First 3) -join ' | ')) ($holders.Count -eq 0)
    Check ("${name}: adds no [ ] to a text of the panel ({0})" -f (($markup | Select-Object -First 3) -join ' | ')) ($markup.Count -eq 0)
    Check ("${name}: keeps the spaces at the start and end of each text ({0})" -f (($edges | Select-Object -First 3) -join ' | ')) ($edges.Count -eq 0)
    # Words the user has to type: plain letters, so they can be typed on any keyboard and compared exactly.
    $typed = $true
    foreach ($word in 'DELETE', 'YES') { if ($table.ContainsKey($word) -and "$($table[$word])" -cnotmatch '^[A-Z]+$') { $typed = $false } }
    if ($table.ContainsKey('y') -and "$($table['y'])" -cnotmatch '^[a-z]$') { $typed = $false }
    Check "${name}: the words the user types (DELETE, YES, y) are plain letters" $typed
}

Write-Host ''
if ($script:failures -gt 0) { Write-Host "$($script:failures) check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.' -ForegroundColor Green
