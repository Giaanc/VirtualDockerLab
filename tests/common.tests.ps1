<#
common.tests.ps1 - Tests of Get-SavedConfig, Get-Language and the translation function T (in scripts\common.ps1).
Works only on temporary files: it reads neither the real config.json nor the lang folder of the repository.
Exits with code 1 if any check fails.
  powershell -ExecutionPolicy Bypass -File .\tests\common.tests.ps1
#>
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\common.ps1')
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('docker-vm-tests-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
$script:failures = 0
function Check([string]$Name, [bool]$Condition) {
    if ($Condition) { Write-Host "  ok     $Name" -ForegroundColor Green }
    else { Write-Host "  FAIL   $Name" -ForegroundColor Red; $script:failures++ }
}
function Test-Throws([scriptblock]$Code) { try { & $Code | Out-Null; return $false } catch { return $true } }
function Write-Sample([string]$Path, [string]$Text) { [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false))) }

# Everything below points at temporary files; the language variable is restored at the end.
$savedLang = $env:VDL_LANG
$script:ConfigFile = Join-Path $tmp 'config.json'
$script:LangFolder = Join-Path $tmp 'lang'
New-Item -ItemType Directory -Path $script:LangFolder | Out-Null
$langFile = Join-Path $script:LangFolder 'xx.json'

Write-Host 'Saved configuration'
Check 'no config.json: $null' ($null -eq (Get-SavedConfig))
Write-Sample $script:ConfigFile ''
Check 'empty config.json: $null' ($null -eq (Get-SavedConfig))
Write-Sample $script:ConfigFile '{ "vmrun": "C:\\VMware\\vmrun.exe", '
Check 'malformed config.json: $null' ($null -eq (Get-SavedConfig))

Write-Sample $script:ConfigFile ('{ "vmrun": "C:\\VMware\\vmrun.exe", "vmx": "D:\\vm\\docker-vm.vmx", "ip": "192.168.50.10", ' +
    '"ipAnfitrion": "192.168.50.1", "instalacion": "D:\\repo", "repositorio": "someone/VirtualDockerLab", ' +
    '"buscarActualizaciones": false, "activarContexto": true, "version": "1.0.0", "urlVersion": "https://example.org/VERSION" }')
$c = Get-SavedConfig
Check 'config written by 1.0.0: the old key names are read under the new ones' ($c.hostIp -eq '192.168.50.1' -and $c.installDir -eq 'D:\repo' -and $c.repository -eq 'someone/VirtualDockerLab' -and $c.versionUrl -eq 'https://example.org/VERSION')
Check '  false and true values come through as booleans' ($c.checkForUpdates -is [bool] -and -not $c.checkForUpdates -and $c.activateContext -is [bool] -and $c.activateContext)
Check '  the keys whose name did not change keep their value' ($c.vmrun -eq 'C:\VMware\vmrun.exe' -and $c.vmx -eq 'D:\vm\docker-vm.vmx' -and $c.ip -eq '192.168.50.10' -and $c.version -eq '1.0.0')
Check '  a key that is in neither form is $null' ($null -eq $c.language)
Check '  the object has exactly the new key names, in order' ((@($c.PSObject.Properties | ForEach-Object { $_.Name }) -join ',') -ceq 'vmrun,vmx,ip,hostIp,installDir,repository,checkForUpdates,activateContext,version,versionUrl,language')

Write-Sample $script:ConfigFile '{ "hostIp": "10.0.0.1", "ipAnfitrion": "10.9.9.9", "checkForUpdates": true, "buscarActualizaciones": false, "language": "pt" }'
$c = Get-SavedConfig
Check 'when both names are there, the new one wins' ($c.hostIp -eq '10.0.0.1' -and $c.checkForUpdates -eq $true -and $c.language -eq 'pt')

Write-Sample $script:ConfigFile '{ "vmx": "D:\\vm\\docker-vm.vmx" }'
$c = Get-SavedConfig
Check 'checkForUpdates and activateContext missing: $null, but the properties exist' ($null -eq $c.checkForUpdates -and $null -eq $c.activateContext -and $null -ne $c.PSObject.Properties['checkForUpdates'] -and $null -ne $c.PSObject.Properties['activateContext'])

Write-Host 'Language'
Write-Sample $script:ConfigFile '{ "language": "PT" }'
$env:VDL_LANG = 'ES'
Check 'VDL_LANG comes first, in lower case' ((Get-Language) -ceq 'es')
$env:VDL_LANG = $null
Check 'without VDL_LANG: the language in config.json, in lower case' ((Get-Language) -ceq 'pt')
Remove-Item -LiteralPath $script:ConfigFile
Check 'without either: English, whatever the display language of Windows is' ((Get-Language) -ceq 'en')
New-Item -ItemType Directory -Path $script:LangFolder -Force | Out-Null
Write-Sample (Join-Path $script:LangFolder 'es.json') '{}'
Write-Sample (Join-Path $script:LangFolder 'pt.json') '{}'
Write-Sample (Join-Path $script:LangFolder 'notes.txt') 'x'
Check 'Get-AvailableLanguages: English first, then the tables of the lang folder' ((@(Get-AvailableLanguages) -join ',') -ceq 'en,es,pt')
Remove-Item -LiteralPath (Join-Path $script:LangFolder 'es.json'), (Join-Path $script:LangFolder 'pt.json'), (Join-Path $script:LangFolder 'notes.txt') -Force

Write-Host 'Translations (T)'
$env:VDL_LANG = 'xx'
$script:Translations = $null
Check 'no table for the language: the English text' ((T 'Install finished.') -ceq 'Install finished.')
Check '  formatted with the arguments' ((T 'Ubuntu {0} on {1}' '24.04' 'VMware') -ceq 'Ubuntu 24.04 on VMware')
Check '  without arguments, braces are not formatted' ((T 'Literal {braces} {0}') -ceq 'Literal {braces} {0}')

$accented = 'Instalaci' + [char]0x00F3 + 'n terminada.'
Write-Sample $langFile ('{ "Install finished.": "' + $accented + '", "Ubuntu {0} on {1}": "Ubuntu {0} in {1}", "Abc": "upper", "abc": "lower", ' +
    '"Bad format {0}": "Bad translation {0", "Missing argument {0}": "Wrong placeholder {1}", "Number": 5 }')
$script:Translations = $null
Check 'translation from lang\<code>.json, read as UTF-8' ((T 'Install finished.') -ceq $accented)
Check '  formatted with the arguments' ((T 'Ubuntu {0} on {1}' '24.04' 'VMware') -ceq 'Ubuntu 24.04 in VMware')
Check '  keys that differ only in letter case are separate entries' ((T 'Abc') -ceq 'upper' -and (T 'abc') -ceq 'lower')
Check '  lookups are case-sensitive: other casing gives the English text' ((T 'ABC') -ceq 'ABC' -and (T 'install finished.') -ceq 'install finished.')
Check '  a key that is not in the table: the English text, formatted' ((T 'Not translated {0}' 7) -ceq 'Not translated 7')
Check '  a value that is not text is ignored' ((T 'Number') -ceq 'Number')
Check '  a bad format string returns the text unformatted' ((T 'Bad format {0}' 'x') -ceq 'Bad translation {0')
Check '  a placeholder without its argument returns the text unformatted' ((T 'Missing argument {0}' 'x') -ceq 'Wrong placeholder {1}')
Check '  also when the bad format string is the English text' ((T 'Broken {0' 'x') -ceq 'Broken {0')
$warning = (Write-Warn 'text' 6>&1 | Out-String)
Write-Sample $langFile '{ "WARNING": "AVISO" }'
$script:Translations = $null
$warningEs = (Write-Warn 'text' 6>&1 | Out-String)
Check 'Write-Warn prints the translated word for WARNING' ($warning -match 'WARNING: text' -and $warningEs -match 'AVISO: text')

Write-Sample $langFile '{ "Install finished.": "first" }'
$script:Translations = $null
[void](T 'Install finished.')
Write-Sample $langFile '{ "Install finished.": "second" }'
Check 'the table is loaded once: a later change to the file is not seen' ((T 'Install finished.') -ceq 'first')
$script:Translations = $null
Check '  until the cached table is reset' ((T 'Install finished.') -ceq 'second')

[System.IO.File]::WriteAllText($langFile, '{ "Install finished.": "with BOM" }', (New-Object System.Text.UTF8Encoding($true)))
$script:Translations = $null
Check 'a table saved with a BOM is read too' ((T 'Install finished.') -ceq 'with BOM')

$env:VDL_LANG = $null
Write-Sample $script:ConfigFile '{ "language": "xx" }'
$script:Translations = $null
Check 'the language in config.json chooses the table' ((T 'Install finished.') -ceq 'with BOM')
Remove-Item -LiteralPath $script:ConfigFile
$env:VDL_LANG = 'xx'

Write-Sample $langFile '{ "Install finished.": "Done.", '
$script:Translations = $null
Check 'malformed JSON: no error, the English text' (-not (Test-Throws { T 'Install finished.' }) -and (T 'Install finished.') -ceq 'Install finished.')
Write-Sample $langFile '[ "Install finished.", "Done." ]'
$script:Translations = $null
Check 'JSON that is not an object: no error, the English text' (-not (Test-Throws { T 'Install finished.' }) -and (T 'Install finished.') -ceq 'Install finished.')
$script:LangFolder = $null
$script:Translations = $null
Check 'no lang folder at all: no error, the English text' (-not (Test-Throws { T 'Install finished.' }) -and (T 'Install finished.') -ceq 'Install finished.')

# Get-CloudInitText reads the real template of the repository (it is not modified)
$script:Translations = $null
$filled = Get-CloudInitText 'user-data.yaml' @{ PUBLIC_KEY = 'ssh-ed25519 AAAA test'; GATEWAY_IP = '192.168.50.2'; HOST_IP = '192.168.50.1' }
Check 'Get-CloudInitText: replaces every placeholder of user-data.yaml' ($filled -notmatch '\{\{[A-Z_]+\}\}' -and $filled.Contains('ssh-ed25519 AAAA test') -and $filled.Contains('192.168.50.1'))
Check 'Get-CloudInitText: the text has LF line endings only' (-not $filled.Contains("`r"))
Check 'Get-CloudInitText: a placeholder without a value is an error' (Test-Throws { Get-CloudInitText 'user-data.yaml' @{ PUBLIC_KEY = 'x'; GATEWAY_IP = '192.168.50.2' } })
$guestScript = [System.IO.File]::ReadAllText((Join-Path (Split-Path -Parent $PSScriptRoot) 'cloud-init\guest-sync.py'))
Check 'guest-sync.py: has each of the two values sync-vm.ps1 fills in exactly once, and is ASCII' (([regex]::Matches($guestScript, '"@@USER_DATA@@"').Count -eq 1) -and ([regex]::Matches($guestScript, '"@@SIGNATURE@@"').Count -eq 1) -and ($guestScript -notmatch '[^\x00-\x7F]'))

$env:VDL_LANG = $savedLang
$script:Translations = $null
Remove-Item -LiteralPath $tmp -Recurse -Force
Write-Host ''
if ($script:failures -gt 0) { Write-Host "$($script:failures) check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.' -ForegroundColor Green
