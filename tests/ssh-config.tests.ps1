<#
ssh-config.tests.ps1 - Tests of the function that edits ~/.ssh/config (Update-SshConfig, in scripts\common.ps1).
Works only on temporary files: it does not touch the real ~/.ssh/config. No dependencies.
  powershell -ExecutionPolicy Bypass -File .\tests\ssh-config.tests.ps1     (Windows PowerShell 5.1)
  pwsh -File .\tests\ssh-config.tests.ps1                                   (PowerShell 7)
Exits with code 1 if any check fails.
#>
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\common.ps1')

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('docker-vm-tests-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
$script:failures = 0
$script:n = 0

function New-Sample([string]$Text) {
    # Creates a test file with exactly that content and returns its path. $null = do not create the file.
    $script:n++
    $path = Join-Path $tmp ("config-$($script:n)")
    if ($null -ne $Text) { [System.IO.File]::WriteAllText($path, $Text, (New-Object System.Text.UTF8Encoding($false))) }
    return $path
}
function Read-Sample([string]$Path) { if (Test-Path -LiteralPath $Path) { return [System.IO.File]::ReadAllText($Path) } else { return $null } }
function Check([string]$Name, [bool]$Condition) {
    if ($Condition) { Write-Host "  ok     $Name" -ForegroundColor Green }
    else { Write-Host "  FAIL   $Name" -ForegroundColor Red; $script:failures++ }
}
function Test-Throws([scriptblock]$Code) { try { & $Code | Out-Null; return $false } catch { return $true } }

$block = Get-SshBlock '192.168.50.10' 'C:\path with spaces\scripts\docker-vm.ps1'
$block2 = Get-SshBlock '192.168.60.10' 'C:\other\scripts\docker-vm.ps1'
$blockText = ($block -join "`r`n") + "`r`n"
$foreign = "Host vps`r`n    HostName example.org`r`n    User me`r`n`r`nHost *`r`n    ServerAliveInterval 30`r`n"

Write-Host 'Install'
$f = New-Sample $null
$changed = Update-SshConfig -Path $f -Block $block
Check 'no file: creates it with just the block' ($changed -and (Read-Sample $f) -eq $blockText)

$f = New-Sample $foreign
[void](Update-SshConfig -Path $f -Block $block)
Check 'with content: block on top, a blank line, and the rest intact' ((Read-Sample $f) -eq ($blockText + "`r`n" + $foreign))
Check 'leaves a backup (.docker-vm.bak) with the original content' ((Read-Sample "$f.docker-vm.bak") -eq $foreign)

$before = Read-Sample $f
$changed = Update-SshConfig -Path $f -Block $block
Check 'running it again changes nothing' ((-not $changed) -and (Read-Sample $f) -eq $before)

[void](Update-SshConfig -Path $f -Block $block2)
[void](Update-SshConfig -Path $f -Block $block)
Check 'changing the block and back: no extra blank lines' ((Read-Sample $f) -eq $before)

Write-Host 'Uninstall'
$changed = Update-SshConfig -Path $f
Check 'removes the block and leaves the rest exactly as it was' ($changed -and (Read-Sample $f) -eq $foreign)

$f = New-Sample $blockText
[void](Update-SshConfig -Path $f)
Check 'file that only had the block: ends up empty' ((Read-Sample $f) -eq '')

$f = New-Sample $foreign
$changed = Update-SshConfig -Path $f
Check 'no block: neither touches the file nor makes a backup' ((-not $changed) -and (Read-Sample $f) -eq $foreign -and -not (Test-Path -LiteralPath "$f.docker-vm.bak"))

$odd = "`r`n`r`nHost vps`r`n    User me"
$f = New-Sample $odd
$changed = Update-SshConfig -Path $f
Check 'no block, blank lines at the start and no final newline: not touched either' ((-not $changed) -and (Read-Sample $f) -eq $odd)

$f = New-Sample ($blockText + "`r`n" + "Host single`r`n")
[void](Update-SshConfig -Path $f)
Check 'a single other line: kept' ((Read-Sample $f) -eq "Host single`r`n")

Write-Host 'Tricky cases'
$broken = ($block[0..3] -join "`r`n") + "`r`n" + $foreign
$f = New-Sample $broken
Check 'begin marker without end marker: error' (Test-Throws { Update-SshConfig -Path $f })
Check '  and the file is left intact' ((Read-Sample $f) -eq $broken)
Check '  also when installing' ((Test-Throws { Update-SshConfig -Path $f -Block $block }) -and (Read-Sample $f) -eq $broken)

$own = "Host docker-vm`r`n    HostName 10.0.0.5`r`n"
$f = New-Sample $own
Check 'docker-vm entry not added by the installer: error when installing' ((Test-Throws { Update-SshConfig -Path $f -Block $block }) -and (Read-Sample $f) -eq $own)

foreach ($form in 'Host=docker-vm', 'Host "docker-vm"', 'Host other docker-vm-panel') {
    $f = New-Sample ("$form`r`n    HostName 10.0.0.5`r`n")
    Check "foreign entry written as [$form]: error when installing" (Test-Throws { Update-SshConfig -Path $f -Block $block })
}

$similar = "Host my-docker-vm-old`r`n    HostName 10.0.0.6`r`n"
$f = New-Sample $similar
Check 'a similar name (my-docker-vm-old) does not get in the way' (-not (Test-Throws { Update-SshConfig -Path $f -Block $block }))

$lf = "Host vps`n    HostName example.org`n"
$f = New-Sample $lf
[void](Update-SshConfig -Path $f -Block $block)
Check 'file with LF line endings: stays LF' (-not ((Read-Sample $f).Contains("`r")))
[void](Update-SshConfig -Path $f)
Check '  and removing the block makes it identical again' ((Read-Sample $f) -eq $lf)

$noFinal = "Host vps`r`n    HostName example.org"
$f = New-Sample $noFinal
[void](Update-SshConfig -Path $f -Block $block)
[void](Update-SshConfig -Path $f)
Check 'file without a final newline: the last line is not lost' ((Read-Sample $f) -eq ($noFinal + "`r`n"))

$gaps = "`r`n`r`nHost a`r`n    User x`r`n`r`n`r`nHost b`r`n    User y`r`n`r`n"
$f = New-Sample $gaps
[void](Update-SshConfig -Path $f -Block $block)
[void](Update-SshConfig -Path $f)
Check 'blank lines in between are kept' ((Read-Sample $f) -eq "Host a`r`n    User x`r`n`r`n`r`nHost b`r`n    User y`r`n")

$f = New-Sample ''
[void](Update-SshConfig -Path $f -Block $block)
Check 'empty file: ends up with just the block' ((Read-Sample $f) -eq $blockText)

$f = Join-Path $tmp 'not-created\config'
$changed = Update-SshConfig -Path $f -Block $block
Check 'file and folder that do not exist: creates both, with just the block' ($changed -and (Read-Sample $f) -eq $blockText -and -not (Test-Path -LiteralPath "$f.docker-vm.bak"))

Write-Host 'Encoded command'
$line = $block | Where-Object { $_ -like 'Match originalhost*' }
$b64 = ($line -split ' ')[-1].TrimEnd('"')
$command = [System.Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($b64))
Check 'the Match line carries the path in single quotes and the action start' ($command -eq "`$ProgressPreference = 'SilentlyContinue'; & 'C:\path with spaces\scripts\docker-vm.ps1' start; exit `$LASTEXITCODE")
$withApostrophe = Get-SshBlock '192.168.50.10' "C:\O'Brien\scripts\docker-vm.ps1"
$b64 = ((($withApostrophe | Where-Object { $_ -like 'Match originalhost*' }) -split ' ')[-1]).TrimEnd('"')
$command = [System.Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($b64))
Check 'an apostrophe in the path is doubled' ($command.Contains("'C:\O''Brien\scripts\docker-vm.ps1'"))
Check 'the Match line has no inner double quotes' ((($line.ToCharArray() | Where-Object { $_ -eq '"' }).Count) -eq 2)

function Get-FileBase64([string]$Path) { return [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Path)) }
function New-SampleBytes([byte[]]$Data) {
    $script:n++
    $path = Join-Path $tmp ("config-$($script:n)")
    [System.IO.File]::WriteAllBytes($path, $Data)
    return $path
}
$ascii = [System.Text.Encoding]::ASCII

Write-Host 'File encoding'
# "# Se" + n with tilde in ANSI (0xF1) + "or" ...: a file that is not valid UTF-8
$ansi = [byte[]]($ascii.GetBytes('# Se') + [byte]0xF1 + $ascii.GetBytes("or`r`nHost a`r`n    User x`r`n"))
$f = New-SampleBytes $ansi
[void](Update-SshConfig -Path $f -Block $block)
$afterBytes = [System.IO.File]::ReadAllBytes($f)
Check 'ANSI file: the byte of the accented letter is still there after installing' (($afterBytes | Where-Object { $_ -eq 0xF1 }).Count -eq 1 -and ($afterBytes | Where-Object { $_ -eq 0xEF -or $_ -eq 0xBF }).Count -eq 0)
[void](Update-SshConfig -Path $f)
Check '  and removing the block leaves it byte for byte as it was' ((Get-FileBase64 $f) -eq [Convert]::ToBase64String($ansi))

# the same in UTF-8 (0xC3 0xB1)
$utf8 = [byte[]]($ascii.GetBytes('# Se') + [byte]0xC3 + [byte]0xB1 + $ascii.GetBytes("or`r`nHost a`r`n    User x`r`n"))
$f = New-SampleBytes $utf8
[void](Update-SshConfig -Path $f -Block $block)
[void](Update-SshConfig -Path $f)
Check 'UTF-8 file with accented letters: byte for byte the same' ((Get-FileBase64 $f) -eq [Convert]::ToBase64String($utf8))

$withBom = [byte[]]([byte[]](0xEF, 0xBB, 0xBF) + $ascii.GetBytes("Host a`r`n    User x`r`n"))
$f = New-SampleBytes $withBom
[void](Update-SshConfig -Path $f -Block $block)
$afterBytes = [System.IO.File]::ReadAllBytes($f)
Check 'file with BOM: the BOM stays at the start and not in the middle' ($afterBytes[0] -eq 0xEF -and $afterBytes[1] -eq 0xBB -and $afterBytes[2] -eq 0xBF -and ($afterBytes | Where-Object { $_ -eq 0xBB }).Count -eq 1)
[void](Update-SshConfig -Path $f)
Check '  and removing the block leaves it byte for byte as it was' ((Get-FileBase64 $f) -eq [Convert]::ToBase64String($withBom))

Write-Host 'Block written by 1.0.0'
# 1.0.0 wrote the same block under a Spanish begin marker. Any line starting with "# >>> docker-vm" opens the block.
$legacyMarker = '# >>> docker-vm (lo gestiona instalar.ps1; para quitarlo usa desinstalar.ps1) >>>'
$legacyBlockText = ((@($legacyMarker) + $block2[1..($block2.Count - 1)]) -join "`r`n") + "`r`n"
Check 'the begin marker is the English one' ($block[0] -ceq '# >>> docker-vm (managed by install.ps1; remove it with uninstall.ps1) >>>' -and $block[0] -ceq $script:BeginMarker)
$f = New-Sample ($legacyBlockText + "`r`n" + $foreign)
$changed = Update-SshConfig -Path $f -Block $block
Check '1.0.0 block: install replaces it and leaves the rest intact' ($changed -and (Read-Sample $f) -ceq ($blockText + "`r`n" + $foreign))
$f = New-Sample ($legacyBlockText + "`r`n" + $foreign)
$changed = Update-SshConfig -Path $f
Check '1.0.0 block: uninstall removes it and leaves the rest byte for byte' ($changed -and (Get-FileBase64 $f) -eq [Convert]::ToBase64String($ascii.GetBytes($foreign)))
$f = New-SampleBytes ([byte[]]($ascii.GetBytes($legacyBlockText + "`r`n") + $ansi))
[void](Update-SshConfig -Path $f)
Check '1.0.0 block above an ANSI file: uninstall leaves the ANSI bytes as they were' ((Get-FileBase64 $f) -eq [Convert]::ToBase64String($ansi))

Write-Host 'What ssh understands'
Check 'the command uses the full path of powershell.exe' ($line -match ' !exec "[A-Za-z]:/[^" ]*/System32/WindowsPowerShell/v1\.0/powershell\.exe -NoProfile ')
Check 'the block ends by closing the condition (Match all)' ($block[$block.Count - 2] -eq 'Match all')
$next = $block[[array]::IndexOf($block, $line) + 1]
Check 'if the VM is not started, ProxyCommand (full path) drops the connection' ($next -match '^    ProxyCommand [A-Za-z]:/[^" ]*/System32/WindowsPowerShell/v1\.0/powershell\.exe -NoProfile -NonInteractive -Command exit 1$')
$fast = Get-SshBlock '192.168.50.10' 'D:\repos\docker-vm\scripts\docker-vm.ps1' 'D:\repos\docker-vm\bin\check-running.exe'
Check 'with the checker in a plain path, the condition runs it directly, with / and no arguments' (@($fast | Where-Object { $_ -ceq 'Match originalhost docker-vm !exec "D:/repos/docker-vm/bin/check-running.exe"' }).Count -eq 1)
Check '  and the rest of the block is the same' ((@($fast | Where-Object { $_ -notlike 'Match originalhost*' }) -join '|') -ceq (@($block | Where-Object { $_ -notlike 'Match originalhost*' }) -join '|'))
foreach ($path in 'D:\my repos\bin\check-running.exe', "D:\O'Brien\bin\check-running.exe", 'D:\100%\bin\check-running.exe', 'D:\a&b\bin\check-running.exe', '\\server\share\bin\check-running.exe', ('D:\a' + [char]0xF1 + 'o\bin\check-running.exe')) {
    $slow = Get-SshBlock '192.168.50.10' 'C:\path with spaces\scripts\docker-vm.ps1' $path
    Check "with the checker in [$path], which needs quotes: PowerShell with the encoded command" (($slow -join '|') -ceq ($block -join '|'))
}
if (Get-Command ssh -ErrorAction SilentlyContinue) {
    # General options of the user at the top of their file: they must still apply to any server.
    $f = New-Sample "ServerAliveInterval 37`r`nHost vps`r`n    HostName example.org`r`n"
    [void](Update-SshConfig -Path $f -Block $block)
    $ErrorActionPreference = 'Continue'
    $resolved = & ssh -F $f -G other-server 2>$null
    $ErrorActionPreference = 'Stop'
    Check 'the general options of the user still apply to other servers' ([bool]($resolved | Where-Object { $_ -eq 'serveraliveinterval 37' }))
    Check 'other servers inherit nothing from docker-vm' (-not ($resolved | Where-Object { $_ -like 'user dvm' -or $_ -like '*docker-vm_ed25519*' }))
} else {
    Write-Host '  (no ssh in PATH: two checks skipped)' -ForegroundColor Yellow
}

Write-Host 'Paths with quotes'
foreach ($case in @(@('straight apostrophe', "C:\O'Brien\scripts\docker-vm.ps1"), @('typographic apostrophe', ("C:\Ana" + [char]0x2019 + "s repos\scripts\docker-vm.ps1")))) {
    $bl = Get-SshBlock '192.168.50.10' $case[1]
    $encoded = ((($bl | Where-Object { $_ -like 'Match originalhost*' }) -split ' ')[-1]).TrimEnd('"')
    $text = [System.Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($encoded))
    $parseErrors = $null; $tokens = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$parseErrors)
    $literal = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.StringConstantType -eq 'SingleQuoted' }, $true) | Where-Object { $_.Value -like '*docker-vm.ps1' } | Select-Object -First 1
    Check "path with $($case[0]): the command is valid PowerShell and the path arrives intact" ($parseErrors.Count -eq 0 -and $literal -and $literal.Value -ceq $case[1])
}

Remove-Item -LiteralPath $tmp -Recurse -Force
Write-Host ''
if ($script:failures -gt 0) { Write-Host "$($script:failures) check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.' -ForegroundColor Green
