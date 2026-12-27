# Uses synthetic profiles only. No registry, network, production data or UI.
[CmdletBinding()]
param([string] $BackupExe, [string] $LegacyBackupExe)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.Security
$tmp = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\.cache'))
$run = Join-Path $tmp ('YunxianBackup-' + [Guid]::NewGuid().ToString('N'))
$before = $env:YUNXIAN_APP_DATA
$utf8 = [Text.UTF8Encoding]::new($false)
$checks = 0
$mutexName = 'Local\YunxianClient.SingleInstance.v1'
function Assert-BackupResult([bool] $Condition, [string] $Label) {
    if (!$Condition) { throw "Failed: $Label" }
    $script:checks++
    Write-Host "PASS $Label"
}
function Invoke-BackupTool([string] $Command, [string] $File, [int] $Code, [string] $Label) {
    $process = Start-Process -FilePath $BackupExe -ArgumentList @("--$Command", ('"' + $File + '"')) -WindowStyle Hidden -PassThru
    if (!$process.WaitForExit(15000)) { throw "Timed out: $Label" }
    Assert-BackupResult ($process.ExitCode -eq $Code) "$Label (exit $($process.ExitCode))"
}
function Write-TestData([string] $Name, [string] $Contents) {
    [IO.File]::WriteAllText((Join-Path $env:YUNXIAN_APP_DATA $Name), $Contents, $utf8)
}
function New-TestKey {
    # Same wire format as FileDeviceKeyStore. This dummy 32-byte buffer is
    # never enrolled, paired with a server or written in plaintext.
    $encrypted = [Security.Cryptography.ProtectedData]::Protect(
        [byte[]]::new(32), $utf8.GetBytes('yunxian.device-key.v1'), 'CurrentUser')
    return [byte[]]($utf8.GetBytes('YXK1') + $encrypted)
}
function Write-TestArchive([string] $Path, [string] $Text) {
    $entropy = $utf8.GetBytes('yunxian.backup.v1')
    $user = [Security.Cryptography.ProtectedData]::Protect($utf8.GetBytes($Text), $entropy, 'CurrentUser')
    $blob = [Security.Cryptography.ProtectedData]::Protect($user, $entropy, 'LocalMachine')
    [IO.File]::WriteAllBytes($Path, $blob)
}

New-Item -ItemType Directory -Path $run | Out-Null
try {
    if (!$BackupExe) {
        $BackupExe = Join-Path $run 'YunxianBackup.exe'
        & "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /target:winexe /platform:x64 /optimize+ /codepage:65001 "/out:$BackupExe" "$PSScriptRoot\Backup.cs"
        if ($LASTEXITCODE -ne 0) { throw 'Backup.cs compilation failed' }
    }
    $BackupExe = (Resolve-Path -LiteralPath $BackupExe).Path
    $source = Join-Path $run 'source profile'
    $target = Join-Path $run 'target profile'
    $env:YUNXIAN_APP_DATA = $source
    $file = Join-Path $run ('copy ' + [char]0x4e91 + [char]0x5f26 + '.yxbak')
    $invalid = Join-Path $run 'invalid.yxbak'
    New-Item -ItemType Directory -Path "$source\keys", "$source\runtime", "$source\logs", "$target\keys" | Out-Null
    Invoke-BackupTool backup $file 1 'empty profile refused'
    $public = [Convert]::ToBase64String([byte[]](1..32))
    $servers = '{"schema":1,"servers":[{"id":"lab","label":"Synthetic profile","endpoint":"example.invalid:51820","publicKey":"' + $public + '","deviceId":"test","keyRef":"device-test","addresses":["192.0.2.1/32","2001:db8::2/128"],"allowedRoutes":["0.0.0.0/0","::/0"],"healthCheckUrl":"https://example.invalid/status","mtu":1420,"persistentKeepalive":15}]}'
    $rules = '{"schema":1,"version":7,"rules":[{"id":"sample","kind":"domain","target":"website.invalid","action":"direct","enabled":true},{"id":"app","kind":"app","target":"sample.exe","action":"default"},{"id":"keyword","kind":"domain","target":"internal","match":"keyword","action":"server"}]}'
    $prefs = '{"flutter.dark":true,"flutter.serverSelection":"auto","flutter.autoReconnect":false,"flutter.monthlyQuotaGB":25,"flutter.retentionDays":0,"flutter.loginAutoConnect":true,"flutter.tun":true,"flutter.proxy":false,"flutter.mode":"global","flutter.lanPreference":false,"extra":"excluded"}'
    Write-TestData 'servers.json' $servers
    Write-TestData 'rules.json' $rules
    Write-TestData 'shared_preferences.json' $prefs
    foreach ($name in 'usage.json','runtime\probe.yaml','logs\events.log','keys\unused.key') {
        Write-TestData $name 'excluded'
    }
    Invoke-BackupTool backup $file 1 'missing referenced key refused'
    Write-TestData 'keys\device-test.key' 'malformed'
    Invoke-BackupTool backup $file 1 'unencrypted key refused'
    [IO.File]::WriteAllBytes("$source\keys\device-test.key", (New-TestKey))
    # Use a valid key so a missing dependency cannot mask preference errors.
    Write-TestData 'shared_preferences.json' ($prefs.Replace('"global"', '"invalid"'))
    Invoke-BackupTool backup $file 1 'invalid routing mode refused'
    Write-TestData 'shared_preferences.json' ($prefs.Replace('"flutter.tun":true', '"flutter.tun":"true"'))
    Invoke-BackupTool backup $file 1 'invalid intake flag refused'
    Write-TestData 'shared_preferences.json' $prefs
    Write-TestData 'servers.json' ($servers.Replace('device-test', '..\..\outside'.Replace('\','\\')))
    Invoke-BackupTool backup $file 1 'key path escape refused'
    $badServers = [ordered]@{
        'invalid peer public key' = $servers.Replace($public, 'dummy')
        'zero peer public key' = $servers.Replace($public, [Convert]::ToBase64String([byte[]]::new(32)))
        'invalid endpoint port' = $servers.Replace(':51820', ':65536')
        'invalid address prefix' = $servers.Replace('/128', '/129')
        'duplicate address family' = $servers.Replace('2001:db8::2/128', '192.0.2.2/32')
        'invalid route' = $servers.Replace('0.0.0.0/0', '10/8')
        'invalid optional field type' = $servers.Replace('1420', '"1420"')
        'unexpected sensitive field' = $servers.Replace('"label":', '"privateKey":"excluded","label":')
    }
    foreach ($case in $badServers.GetEnumerator()) {
        Write-TestData 'servers.json' $case.Value
        Invoke-BackupTool backup $file 1 $case.Key
    }
    Write-TestData 'servers.json' $servers
    Write-TestData 'rules.json' '{"schema":2,"rules":[]}'
    Invoke-BackupTool backup $file 1 'unknown rules version refused'
    $badRules = [ordered]@{
        'broken domain' = $rules.Replace('website.invalid', 'website..invalid')
        'broken process rule' = $rules.Replace('sample.exe', 'bad,name.exe')
        'unknown match type' = $rules.Replace('"match":"keyword"', '"match":"unknown"')
        'duplicate rule id' = $rules.Replace('"id":"keyword"', '"id":"sample"')
        'invalid rule flag' = $rules.Replace('true', '"true"')
        'invalid rule version' = $rules.Replace('"version":7', '"version":"7"')
        'invalid JSON outside Dart parser' = $rules.Replace('"rules"', 'rules')
        'non-JSON leading zero' = $rules.Replace('"version":7', '"version":07')
    }
    foreach ($case in $badRules.GetEnumerator()) {
        Write-TestData 'rules.json' $case.Value
        Invoke-BackupTool backup $file 1 $case.Key
    }
    $recovered = Join-Path $run 'fallback.yxbak'
    Write-TestData 'rules.json.bak' $rules
    Write-TestData 'rules.json' '{'
    Invoke-BackupTool backup $recovered 0 'damaged primary uses known good rules'
    Assert-BackupResult ([IO.File]::ReadAllText("$source\rules.json") -ceq '{') 'export does not modify damaged source'
    Remove-Item -LiteralPath "$source\rules.json.bak"
    Write-TestData 'rules.json' $rules
    # Since 0.6.3 even the baseline tool exports all four manual settings
    # when present. Model older profiles by omitting those keys at the source.
    $legacy = Join-Path $run 'legacy.yxbak'
    $current = $BackupExe
    try {
        if ($LegacyBackupExe) { $BackupExe = (Resolve-Path -LiteralPath $LegacyBackupExe).Path }
        Write-TestData 'shared_preferences.json' '{"flutter.dark":true,"flutter.serverSelection":"failover"}'
        Invoke-BackupTool backup $legacy 0 'export profile without manual intake or routing settings'
    } finally {
        $BackupExe = $current
        Write-TestData 'shared_preferences.json' $prefs
    }
    Assert-BackupResult (!(Test-Path -LiteralPath $file)) 'failed exports did not create a file'
    Invoke-BackupTool backup $file 0 'export protected archive'
    $bytes = [IO.File]::ReadAllBytes($file)
    Assert-BackupResult ($utf8.GetString($bytes) -notmatch 'Synthetic profile|example.invalid|device-test|flutter\.') 'no visible profile metadata'
    # Check the actual protected scope and contents, including excluded inputs.
    $entropy = $utf8.GetBytes('yunxian.backup.v1')
    $userBlob = [Security.Cryptography.ProtectedData]::Unprotect($bytes, $entropy, 'LocalMachine')
    $contents = [Security.Cryptography.ProtectedData]::Unprotect($userBlob, $entropy, 'CurrentUser')
    $snapshot = $utf8.GetString($contents)
    Assert-BackupResult ($snapshot -match 'Synthetic profile' -and $snapshot -notmatch 'excluded|unused|loginAutoConnect|retentionDays|events.log|usage.json|probe.yaml') 'archive allowlist'
    Invoke-BackupTool backup $file 1 'existing backup cannot be overwritten'
    $env:YUNXIAN_APP_DATA = $target
    $bytes[$bytes.Length - 1] = $bytes[$bytes.Length - 1] -bxor 1
    [IO.File]::WriteAllBytes($invalid, $bytes)
    Invoke-BackupTool restore $invalid 1 'modified archive refused'
    Assert-BackupResult (!(Test-Path -LiteralPath "$target\servers.json")) 'invalid restore did not write a profile'
    $lock = [IO.File]::Open("$target\instance.lock", 'OpenOrCreate', 'ReadWrite', 'None')
    try { Invoke-BackupTool restore $file 1 'data directory in use' } finally { $lock.Dispose() }
    $mutex = [Threading.Mutex]::new($false, $mutexName)
    try { Invoke-BackupTool restore $file 1 'client mutex in use' } finally { $mutex.Dispose() }
    Write-TestData 'system-recovery.json.bak' '{}'
    Invoke-BackupTool restore $file 1 'pending recovery refused'
    Remove-Item -LiteralPath "$target\system-recovery.json.bak"
    $originalPrefs = '{"flutter.retentionDays":90,"flutter.loginAutoConnect":false,"flutter.dark":false,"other":3}'
    Write-TestData 'shared_preferences.json' $originalPrefs
    Write-TestData 'rules.json' '{"schema":1,"rules":[]}'
    Write-TestData 'servers.json' '{"schema":1,"servers":[]}'
    Write-TestData 'usage.json' 'unchanged'
    Write-TestData 'rules.json.bak' '{"schema":1,"version":5,"rules":[]}'
    foreach ($change in @(@('example.invalid:51820','example.invalid:0','server'), @('website.invalid','bad..domain','rule'))) {
        $changed = $snapshot.Replace($change[0], $change[1])
        if ($snapshot -ceq $changed) { throw 'Protected fixture did not change.' }
        Write-TestArchive $invalid $changed
        Invoke-BackupTool restore $invalid 1 "malformed $($change[2]) in protected archive refused"
    }
    Assert-BackupResult (([IO.File]::ReadAllText("$target\rules.json") -ceq '{"schema":1,"rules":[]}') -and
        ([IO.File]::ReadAllText("$target\rules.json.bak") -ceq '{"schema":1,"version":5,"rules":[]}') -and
        ([IO.File]::ReadAllText("$target\servers.json") -ceq '{"schema":1,"servers":[]}') -and
        !(Test-Path -LiteralPath "$target\keys\device-test.key")) 'invalid content preserved both local rule generations and catalog'
    # Lock the last target so earlier completed writes must be rolled back.
    $lock = [IO.File]::Open("$target\servers.json", 'Open', 'Read', 'Read')
    try { Invoke-BackupTool restore $file 1 'late write failure' } finally { $lock.Dispose() }
    Assert-BackupResult (([IO.File]::ReadAllText("$target\shared_preferences.json") -ceq $originalPrefs) -and
        ([IO.File]::ReadAllText("$target\rules.json") -ceq '{"schema":1,"rules":[]}') -and
        ([IO.File]::ReadAllText("$target\rules.json.bak") -ceq '{"schema":1,"version":5,"rules":[]}') -and
        !(Test-Path -LiteralPath "$target\keys\device-test.key")) 'changes rolled back'
    Invoke-BackupTool restore $recovered 0 'restore from fallback'
    Assert-BackupResult ([IO.File]::ReadAllText("$target\rules.json") -ceq $rules) 'recovered rules match the valid generation'
    $manual = '{"flutter.tun":false,"flutter.mode":"direct","flutter.proxy":true,"flutter.lanPreference":true}'
    Write-TestData 'shared_preferences.json' $manual
    Write-TestData 'servers.json' '{"schema":1,"servers":[]}'
    Invoke-BackupTool restore $legacy 0 'restore archive without manual intake or routing settings'
    Assert-BackupResult ([IO.File]::ReadAllText("$target\servers.json") -ceq $servers) 'previous catalog restored'
    $merged = [IO.File]::ReadAllText("$target\shared_preferences.json") | ConvertFrom-Json
    Assert-BackupResult ($merged.'flutter.dark' -and $merged.'flutter.serverSelection' -ceq 'failover') 'legacy archive restores present preferences'
    Assert-BackupResult ($merged.'flutter.mode' -ceq 'direct' -and $merged.'flutter.proxy' -and
        !$merged.'flutter.tun' -and $merged.'flutter.lanPreference') 'legacy archive leaves missing preferences intact'
    Write-TestData 'shared_preferences.json' $originalPrefs
    Invoke-BackupTool restore $file 0 'restore in second isolated directory'
    Assert-BackupResult (([IO.File]::ReadAllText("$target\servers.json") -ceq $servers) -and
        ([IO.File]::ReadAllText("$target\rules.json") -ceq $rules) -and
        ([IO.File]::ReadAllText("$target\rules.json.bak") -ceq $rules)) 'catalog and rules match'
    Assert-BackupResult ((Get-FileHash -LiteralPath "$source\keys\device-test.key").Hash -eq
        (Get-FileHash -LiteralPath "$target\keys\device-test.key").Hash) 'encrypted key matches byte for byte'
    $values = [IO.File]::ReadAllText("$target\shared_preferences.json") | ConvertFrom-Json
    Assert-BackupResult ($values.'flutter.mode' -ceq 'global' -and $values.'flutter.tun' -and
        $false -eq $values.'flutter.proxy' -and $false -eq $values.'flutter.lanPreference') 'manual intakes and routing restored'
    Assert-BackupResult ($values.'flutter.dark' -and !$values.'flutter.autoReconnect' -and
        $values.'flutter.serverSelection' -eq 'auto' -and $values.'flutter.monthlyQuotaGB' -eq 25 -and
        $values.'flutter.retentionDays' -eq 90 -and !$values.'flutter.loginAutoConnect' -and $values.other -eq 3) 'safe preference merge'
    Assert-BackupResult (([IO.File]::ReadAllText("$target\usage.json") -ceq 'unchanged') -and
        !(Test-Path -LiteralPath "$target\keys\unused.key") -and !(Test-Path -LiteralPath "$target\logs") -and
        !(Test-Path -LiteralPath "$target\runtime") -and !(Get-ChildItem -LiteralPath $target -Filter '*.restore-*' -Recurse)) 'no unrelated or temporary files'
    Write-Host "Backup checks passed: $checks"
} finally {
    $env:YUNXIAN_APP_DATA = $before
    $resolved = (Resolve-Path -LiteralPath $run).Path
    if ($resolved -eq $run -and $resolved.StartsWith($tmp, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolved) -match '^YunxianBackup-[0-9a-f]{32}$') {
        Remove-Item -Recurse -Force -LiteralPath $resolved
    }
}
