#Requires -Version 5.1
# Run under the intended non-elevated test account. No connection is requested.
# Only a retained baseline installer uses a private substitute for HKCU Run.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $Bundle,
    [string] $BaselineBundle,
    [string] $BaselineReleaseDir,
    [string] $IsccPath,
    [ValidateRange(10,86400)][int] $IdleSeconds = 30
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath "$PSScriptRoot\..\..").ProviderPath
$checks = [Collections.Generic.List[string]]::new()
function Confirm-Check([bool] $Condition, [string] $Name) {
    if (!$Condition) { throw "FAIL $Name" }
    $checks.Add($Name)
    Write-Host "PASS $Name"
}
function Get-Digest([string] $File) {
    (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash.ToLowerInvariant()
}
function Get-VerifiedBundle([string] $Folder, [switch] $AllowLegacy) {
    $dir = (Resolve-Path -LiteralPath $Folder).ProviderPath
    $manifest = Get-Content -LiteralPath "$dir\release.json" -Raw -Encoding UTF8 | ConvertFrom-Json
    $v = $manifest.version
    $legacy = $AllowLegacy -and $v -match '^\d+\.\d+\.\d+\+\d+$'
    if (!$legacy -and $v -notmatch '^\d+\.\d+\.\d+$') { throw 'Unexpected package version' }
    $package = "$dir\Yunxian-$v-windows-x64-setup.exe"
    $sums = Get-Content -LiteralPath "$dir\SHA256SUMS.txt" -Encoding ASCII
    foreach ($item in $package,"$dir\release.json","$dir\YunxianBackup.exe") {
        Confirm-Check ($sums -ccontains "$(Get-Digest $item)  $([IO.Path]::GetFileName($item))") "$v verified $([IO.Path]::GetFileName($item))"
    }
    $info = (Get-Item -LiteralPath $package).VersionInfo
    if ($info.ProductVersion.Trim() -cne $v -or $info.FileVersion.Trim() -cne $v) { throw 'Setup labels differ from manifest.' }
    if (!$legacy) {
        Confirm-Check ($info.ProductVersionRaw.ToString(3) -ceq $v -and $info.FileVersionRaw.ToString() -ceq "$v.0" -and
            [Reflection.AssemblyName]::GetAssemblyName("$dir\YunxianBackup.exe").Version -eq $info.ProductVersionRaw) "$v display and internal versions"
    }
    [pscustomobject]@{ Installer=$package; Version=$v; Manifest="$dir\release.json"; Directory=$dir }
}
$current = Get-VerifiedBundle $Bundle
$Bundle = $current.Directory
$version = $current.Version
$setup = $current.Installer
$id = [guid]::NewGuid().ToString('N')
$test = "$root\.cache\t16-$id"
$install = "$test\云弦 Test"
$profileDir = "$test\profile"
$group = '云弦'
$menu = Join-Path ([Environment]::GetFolderPath('Programs')) $group
$arp = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Yunxian.Windows.x64_is1'
$testRun = "HKCU:\Software\Yunxian\Acceptance\$id"
$run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
function Get-Startup {
    if (Test-Path -LiteralPath $run) {
        (Get-Item -LiteralPath $run).GetValue('Yunxian', $null, 'DoNotExpandEnvironmentNames')
    }
}
if ((Test-Path -LiteralPath $arp) -or (Test-Path -LiteralPath "$env:LOCALAPPDATA\Programs\Yunxian") -or
    (Test-Path -LiteralPath $menu) -or (Test-Path -LiteralPath $testRun) -or
    (Get-Process -Name yunxian,YunxianBackup -ErrorAction SilentlyContinue)) {
    throw 'Use a test profile without an existing Yunxian installation, client or matching shortcut.'
}
function Get-NetworkSnapshot {
    $proxy = Get-Item -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    $values = foreach ($name in 'ProxyEnable','ProxyServer','ProxyOverride','AutoConfigURL') {
        "$name=$($proxy.GetValue($name,'<missing>','DoNotExpandEnvironmentNames'))"
    }
    $routes = Get-NetRoute -PolicyStore ActiveStore | ForEach-Object {
        "$($_.InterfaceIndex)|$($_.DestinationPrefix)|$($_.NextHop)|$($_.RouteMetric)"
    } | Sort-Object
    $services = Get-Service -Name '*yunxian*','*mihomo*' -ErrorAction SilentlyContinue | Sort-Object Name
    # Only equality results, never addresses/registry values, enter the report.
    return @($values; $routes; foreach ($s in $services) { $s.Name }) -join ';'
}
function Invoke-Package([string] $File, [bool] $Uninstall = $false, [string] $BlockReason = '', [string] $Destination = $install, [switch] $ReuseRegisteredDir) {
    $logFile = "$test\$([Guid]::NewGuid().ToString('N')).log"
    $options = @('/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART','/SP-', ('/LOG="' + $logFile + '"'))
    if (!$Uninstall) {
        $options += '/RESTARTEXITCODE=3010'
        if ($ReuseRegisteredDir) {
            if ((Get-ItemProperty -LiteralPath $arp).InstallLocation.TrimEnd('\') -ne $install) {
                throw 'Expected the isolated test registration before reusing its directory.'
            }
        } else { $options += ('/DIR="' + $Destination + '"') }
    }
    $process = Start-Process -FilePath $File -WindowStyle Hidden -PassThru -ArgumentList $options
    if (!$process.WaitForExit(120000)) { throw 'Installer did not finish in two minutes.' }
    if (($process.ExitCode -eq 3010) -or (($process.ExitCode -ne 0) -ne [bool]$BlockReason)) {
        throw "Unexpected installer result $($process.ExitCode), uninstall=$Uninstall, expected block=$BlockReason"
    }
    if ($BlockReason -and !(Select-String -LiteralPath $logFile -SimpleMatch "Yunxian blocked: $BlockReason" -Quiet)) {
        throw "Installer failed for an unexpected reason, expected $BlockReason"
    }
}
function Confirm-Installed([string] $Source, [string] $Label) {
    $details = Get-Content -LiteralPath $Source -Encoding UTF8 -Raw | ConvertFrom-Json
    $record = Get-ItemProperty -LiteralPath $arp
    $runner = (Get-Item -LiteralPath "$install\yunxian.exe").VersionInfo
    $runnerLabel = if ($fixture -and $Source -eq $fixture.Manifest) {
        (Get-Item -LiteralPath "$BaselineReleaseDir\yunxian.exe").VersionInfo.ProductVersion
    } else { $details.version }
    Confirm-Check ($record.DisplayVersion -eq $details.version -and $record.InstallLocation.TrimEnd('\') -eq $install -and
        $record.DisplayName -ceq "云弦 $($details.version)" -and $runner.ProductVersion -ceq $runnerLabel) "$Label registration and version"
    if ($Source -eq $current.Manifest) {
        $raw = (Get-Item -LiteralPath $setup).VersionInfo.ProductVersionRaw
        Confirm-Check ($runner.ProductVersionRaw -eq $raw) "$Label internal client build"
        # Inno's generated uninstaller has its own engine file version.
        # Only its product version belongs to the application.
        $removeInfo = (Get-Item -LiteralPath "$install\unins000.exe").VersionInfo
        Confirm-Check ($removeInfo.ProductVersion.Trim() -ceq $version) "$Label uninstaller product version"
        foreach ($name in 'yunxian.exe','YunxianBackup.exe') {
            $info = (Get-Item -LiteralPath "$install\$name").VersionInfo
            Confirm-Check ($info.ProductVersion.Trim() -ceq $version -and $info.FileVersion.Trim() -ceq $version -and
                $info.FileVersionRaw.ToString() -ceq "$version.0") "$Label public version of $name"
        }
    }
    Confirm-Check ((Get-Digest "$install\release.json") -eq (Get-Digest $Source)) "$Label manifest"
    foreach ($file in $details.files) {
        $path = Join-Path $install $file.path
        if ((Get-Item -LiteralPath $path).Length -ne $file.size -or (Get-Digest $path) -ne $file.sha256) {
            throw "Installed file mismatch: $($file.path)"
        }
    }
    $extra = Get-ChildItem -LiteralPath $install -Recurse -File -Force | Where-Object {
        $relative = $_.FullName.Substring($install.Length+1).Replace('\','/')
        $relative -notin $details.files.path -and $relative -ne 'release.json' -and $relative -notmatch '^unins\d+\.(exe|dat|msg)$'
    }
    Confirm-Check (!$extra) "$Label $($details.files.Count) file hashes and no unexpected files"
    Confirm-Check (@(Get-ChildItem -LiteralPath $menu -File -Filter '*.lnk').Count -eq 3) "$Label shortcuts"
}
function Uninstall-Checked {
    Invoke-Package "$install\unins000.exe" $true
    for ($i=0; $i -lt 60 -and (Test-Path -LiteralPath $install); $i++) { Start-Sleep -Milliseconds 100 }
    Confirm-Check (!(Test-Path -LiteralPath $install) -and !(Test-Path -LiteralPath $menu) -and !(Test-Path -LiteralPath $arp)) 'removed program, menu and uninstall registration'
}
function Confirm-ProfileLaunch([string] $Label) {
    $lines = @(Get-Content -LiteralPath $log).Count
    $script:client = Start-Process -FilePath "$install\yunxian.exe" -WorkingDirectory $install -WindowStyle Hidden -ArgumentList '--autostart' -PassThru
    Start-Sleep -Seconds 5
    $events = @(Get-Content -LiteralPath $log | Select-Object -Skip $lines)
    Confirm-Check (!$client.HasExited -and ($events -match 'login skipped') -and ($events -match 'session passed idle') -and
        !($events -match 'autoConnect started|session started') -and !(Test-Path -LiteralPath "$profileDir\system-recovery.json")) "$Label reached idle"
    $client.Kill()
    if (!$client.WaitForExit(10000)) { throw 'Upgraded client did not exit' }
}
$fixture = $null
$baseline = $null
if ($BaselineReleaseDir) {
    $fixture = & "$PSScriptRoot\build.ps1" -BaselineReleaseDir $BaselineReleaseDir -IsccPath $IsccPath -TestId $id
    $baseline = $fixture
}
if ($BaselineBundle) { $baseline = Get-VerifiedBundle $BaselineBundle -AllowLegacy }
if ($baseline) {
    $oldBuild = (Get-Item -LiteralPath $baseline.Installer).VersionInfo.ProductVersionRaw
    $newBuild = (Get-Item -LiteralPath $setup).VersionInfo.ProductVersionRaw
    # Also exercise replacing a legacy x.y.z+build package of the same build.
    if ($oldBuild -gt $newBuild -or ($oldBuild -eq $newBuild -and $baseline.Version -cne "$version+$($newBuild.Revision)")) {
        throw 'Expected an earlier build or its legacy display format.'
    }
}
$network = Get-NetworkSnapshot
$startup = Get-Startup
$originalData = $env:YUNXIAN_APP_DATA
$originalCore = $env:YUNXIAN_CORE_DIR
$env:YUNXIAN_APP_DATA = $profileDir
$env:YUNXIAN_CORE_DIR = $null
$uninstall = "$install\unins000.exe"
$pending = "$profileDir\system-recovery.json.bak"
[void][IO.Directory]::CreateDirectory($profileDir)
$client = $null
try {
    # Keep this negative case separate. Inno preserves a pre-existing empty
    # directory on uninstall, so the clean-install target must start absent.
    $occupied = "$test\occupied"
    [void][IO.Directory]::CreateDirectory($occupied)
    $foreign = "$occupied\yunxian.exe"
    [IO.File]::WriteAllText($foreign, 'unmanaged')
    Invoke-Package $setup -BlockReason occupied -Destination $occupied
    Confirm-Check ([IO.File]::ReadAllText($foreign) -ceq 'unmanaged' -and !(Test-Path -LiteralPath $arp)) 'unmanaged program not overwritten'
    [IO.File]::Delete($foreign)
    [IO.Directory]::Delete($occupied)
    Invoke-Package $setup
    Confirm-Installed "$Bundle\release.json" 'clean install'
    Invoke-Package $setup -BlockReason relocation -Destination "$test\elsewhere"
    Confirm-Check (!(Test-Path -LiteralPath "$test\elsewhere") -and (Test-Path -LiteralPath $uninstall)) 'second installation path refused'
    Confirm-Check (!(Get-ChildItem -LiteralPath $profileDir -Force)) 'installer did not populate the user profile'
    Confirm-Check ((Get-Digest "$Bundle\YunxianBackup.exe") -eq (Get-Digest "$install\YunxianBackup.exe")) 'portable and installed backup utilities match'
    $backupTest = @{ BackupExe = "$install\YunxianBackup.exe" }
    if ($BaselineBundle) { $backupTest.LegacyBackupExe = "$($baseline.Directory)\YunxianBackup.exe" }
    & "$PSScriptRoot\test-backup.ps1" @backupTest
    Confirm-Check ($true) 'installed backup tool passed the backup suite'
    $client = Start-Process -FilePath "$install\yunxian.exe" -WorkingDirectory $install -WindowStyle Hidden -ArgumentList '--autostart' -PassThru
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $log = "$profileDir\logs\events.log"
    while ($clock.Elapsed.TotalSeconds -lt 15 -and !$client.HasExited) {
        if ((Test-Path -LiteralPath $log) -and (Select-String -LiteralPath $log -SimpleMatch 'session passed idle' -Quiet)) { break }
        Start-Sleep -Milliseconds 200
    }
    Confirm-Check (!$client.HasExited -and (Select-String -LiteralPath $log -SimpleMatch 'login skipped' -Quiet) -and
        (Select-String -LiteralPath $log -SimpleMatch 'session passed idle' -Quiet)) 'isolated client started without auto-connecting'
    Invoke-Package $setup -BlockReason client
    Invoke-Package $uninstall $true client
    Confirm-Check ((Test-Path -LiteralPath $uninstall) -and !$client.HasExited) 'running client blocked replacement and uninstall'
    while ($clock.Elapsed.TotalSeconds -lt $IdleSeconds) {
        if ($client.HasExited -or (Test-Path -LiteralPath "$profileDir\system-recovery.json")) { throw 'Unexpected client exit or network session.' }
        Start-Sleep -Seconds 1
    }
    $client.Refresh()
    Confirm-Check (!$client.HasExited -and $client.Responding -and !(Select-String -LiteralPath $log -Pattern 'autoConnect started|session started' -Quiet)) "idle for $IdleSeconds seconds"
    # Only terminate the idle hidden test instance that this script just created.
    $client.Kill()
    if (!$client.WaitForExit(10000)) { throw 'Idle client did not exit' }
    $lock = [IO.File]::Open("$profileDir\instance.lock", 'Open', 'ReadWrite', 'ReadWrite')
    try {
        Invoke-Package $setup -BlockReason profile
        Invoke-Package $uninstall $true profile
        Confirm-Check (Test-Path -LiteralPath $uninstall) 'profile in another session blocked upgrade and uninstall'
    } finally { $lock.Dispose() }
    $badJournal = "$profileDir\system-recovery.json"
    [void][IO.Directory]::CreateDirectory($badJournal)
    try {
        Invoke-Package $setup -BlockReason recovery
        Invoke-Package $uninstall $true recovery
        Confirm-Check (Test-Path -LiteralPath $uninstall) 'unreadable recovery path was not treated as absent'
    } finally { [IO.Directory]::Delete($badJournal) }
    [IO.File]::WriteAllText($pending, '{}')
    Invoke-Package $setup -BlockReason recovery
    Invoke-Package $uninstall $true recovery
    Confirm-Check ((Test-Path -LiteralPath $uninstall) -and (Test-Path -LiteralPath $pending)) 'unresolved recovery blocked upgrade and uninstall'
    [IO.File]::Delete($pending)
    Uninstall-Checked

    if ($baseline) {
        Invoke-Package $baseline.Installer
        Confirm-Installed $baseline.Manifest 'baseline'
        # A valid synthetic test profile with a protected local key. No active
        # server, autostart registration or login connection is used.
        Add-Type -AssemblyName System.Security
        $encoding = [Text.UTF8Encoding]::new($false)
        $cipher = [Security.Cryptography.ProtectedData]::Protect(
            [byte[]]::new(32), $encoding.GetBytes('yunxian.device-key.v1'), 'CurrentUser')
        $key = "$profileDir\keys\device-check.key"
        [void][IO.Directory]::CreateDirectory("$profileDir\keys")
        [IO.File]::WriteAllBytes($key, [byte[]]($encoding.GetBytes('YXK1') + $cipher))
        $keyDigest = Get-Digest $key
        $public = [Convert]::ToBase64String([byte[]](1..32))
        $day = (Get-Date).AddDays(-45).ToString('yyyy-MM-dd')
        $inputs = @{
            'servers.json' = '{"schema":1,"servers":[{"id":"check","label":"Test","endpoint":"example.invalid:51820","publicKey":"' + $public + '","deviceId":"check","keyRef":"device-check","addresses":["192.0.2.3/32"]}]}'
            'shared_preferences.json' = '{"flutter.dark":true,"flutter.retentionDays":90,"flutter.autoReconnect":false}'
            'rules.json' = '{"schema":1,"version":7,"rules":[{"id":"test","kind":"domain","target":"example.invalid","action":"direct"}]}'
            'usage.json' = '{"schema":1,"days":{"' + $day + '":{"rx":123,"tx":45}},"streams":{}}'
        }
        foreach ($name in $inputs.Keys) { [IO.File]::WriteAllText("$profileDir\$name", $inputs[$name]) }
        function Confirm-Data([string] $Step) {
            if ((Get-Digest $key) -ne $keyDigest) { throw "$Step altered protected key" }
            foreach ($name in $inputs.Keys) {
                if ([IO.File]::ReadAllText("$profileDir\$name") -cne $inputs[$name]) { throw "$Step altered $name" }
            }
            Confirm-Check ($true) "$Step preserved user data"
        }
        # No /DIR override. Normal upgrades and rollbacks must find the
        # original user-selected path even though it is not the default.
        Invoke-Package $setup -ReuseRegisteredDir
        Confirm-Installed "$Bundle\release.json" 'upgrade'
        Confirm-Check (!(Test-Path -LiteralPath "$env:LOCALAPPDATA\Programs\Yunxian")) 'upgrade reused custom path without /DIR'
        Confirm-Data 'upgrade'
        Confirm-ProfileLaunch 'upgrade with existing data'
        Confirm-Data 'first launch after upgrade'
        $prefsPath = "$profileDir\shared_preferences.json"
        $inputs['shared_preferences.json'] = $inputs['shared_preferences.json'].TrimEnd('}') +
            ',"flutter.tun":true,"flutter.proxy":false,"flutter.mode":"global","flutter.lanPreference":false}'
        [IO.File]::WriteAllText($prefsPath, $inputs['shared_preferences.json'])
        Confirm-ProfileLaunch 'saved manual intakes without login auto-connect'
        Confirm-Data 'launch with saved manual intakes'
        $badPrefs = '{"flutter.retentionDays":"90","flutter.dark":"false"}'
        [IO.File]::WriteAllText($prefsPath, $badPrefs)
        [IO.File]::WriteAllText("$profileDir\usage.json.bak", $inputs['usage.json'])
        Confirm-ProfileLaunch 'upgrade with damaged preferences'
        Confirm-Check ([IO.File]::ReadAllText($prefsPath) -ceq $badPrefs -and
            [IO.File]::ReadAllText("$profileDir\usage.json.bak") -ceq $inputs['usage.json']) 'damaged preferences and backup ledger left untouched'
        [IO.File]::WriteAllText($prefsPath, $inputs['shared_preferences.json'])
        Confirm-Data 'invalid retention setting'
        Invoke-Package $baseline.Installer -ReuseRegisteredDir
        Confirm-Installed $baseline.Manifest 'rollback'
        Confirm-Check (!(Test-Path -LiteralPath "$env:LOCALAPPDATA\Programs\Yunxian")) 'rollback reused custom path without /DIR'
        Confirm-Data 'rollback'
        Uninstall-Checked
        Confirm-Data 'uninstall'
    }
    if ($fixture) {
        # Only the test build redirects the Run key. Never set a production Run value.
        Invoke-Package $fixture.Installer
        [void](New-Item -Path $testRun -Force)
        [void](New-ItemProperty -LiteralPath $testRun -Name Yunxian -Value ('"' + $install + '\yunxian.exe" --autostart'))
        Uninstall-Checked
        Confirm-Check ($null -eq (Get-Item -LiteralPath $testRun).GetValue('Yunxian')) 'removed owned test startup entry'
        Invoke-Package $fixture.Installer
        [void](New-ItemProperty -LiteralPath $testRun -Name Yunxian -Value 'foreign' -Force)
        Uninstall-Checked
        Confirm-Check ((Get-Item -LiteralPath $testRun).GetValue('Yunxian') -ceq 'foreign') 'retained unrelated test startup entry'
    }
    Confirm-Check ((Get-Startup) -ceq $startup) 'real startup entry unchanged'
    Confirm-Check ((Get-NetworkSnapshot) -ceq $network) 'system proxy, active routes and matching services unchanged'
    $report = [ordered]@{
        date = (Get-Date -Format o); windows = [Environment]::OSVersion.Version.ToString()
        version = $version; sha256 = Get-Digest $setup; idleSeconds = $IdleSeconds
        baseline = if ($baseline) { $baseline.Version } else { $null }
        releasedBaseline = [bool]$BaselineBundle
        startupFixture = [bool]$fixture
        passed = $checks.Count; checks = $checks
    }
    [IO.File]::WriteAllText("$root\.cache\phase6-install-$version.json", ($report | ConvertTo-Json -Depth 4))
    Write-Host "T16 checks passed: $($checks.Count)"
} finally {
    try {
        if ($client -and !$client.HasExited -and !(Test-Path -LiteralPath "$profileDir\system-recovery.json")) {
            $client.Kill()
            [void]$client.WaitForExit(10000)
        }
        if ((Test-Path -LiteralPath $pending) -and [IO.File]::ReadAllText($pending) -ceq '{}') { [IO.File]::Delete($pending) }
        if (Test-Path -LiteralPath $uninstall) { Uninstall-Checked }
        if (Test-Path -LiteralPath $testRun) { Remove-Item -LiteralPath $testRun -Force }
    } finally {
        $env:YUNXIAN_APP_DATA = $originalData
        $env:YUNXIAN_CORE_DIR = $originalCore
    }
}
