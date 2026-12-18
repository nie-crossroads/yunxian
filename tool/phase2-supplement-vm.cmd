@echo off
setlocal
set "YUNXIAN_SUPPLEMENT_SCRIPT=%~f0"
set "YUNXIAN_SUPPLEMENT_TASK=%~n0"
powershell.exe -NoLogo -NoProfile -Command "$ErrorActionPreference = 'Stop'; try { $source = Get-Content -LiteralPath $env:YUNXIAN_SUPPLEMENT_SCRIPT; $marker = [Array]::IndexOf($source, ':POWERSHELL_CODE'); if ($marker -lt 0) { throw 'Script marker not found.' }; & ([ScriptBlock]::Create(($source | Select-Object -Skip ($marker + 1) | Out-String))) } catch { Write-Host $_.Exception.Message -ForegroundColor Red; exit 1 }"
set "YUNXIAN_SUPPLEMENT_STATUS=%ERRORLEVEL%"
pause
exit /b %YUNXIAN_SUPPLEMENT_STATUS%
:POWERSHELL_CODE
$ErrorActionPreference = 'Stop'
$task = $env:YUNXIAN_SUPPLEMENT_TASK
if ($task -notin 'Setup-Phase2-Extra-Origin', 'Setup-Phase2-Extra-Client', 'Run-Phase2-Extra', 'Run-Phase2-DNS-AB', 'Run-Phase2-DNS-AB-Remaining') {
    throw 'Use the filename assigned by the host copy command.'
}
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Right-click this file and choose Run as administrator.'
}

$origin = $task -eq 'Setup-Phase2-Extra-Origin'
$v4Origin = '192.0.2.1'
$v4Client = '192.0.2.2'
$v6Origin = 'fd72:7965:766d::1'
$v6Client = 'fd72:7965:766d::2'
$target = '2001:db8::66:2'
$v4 = if ($origin) { $v4Origin } else { $v4Client }
$lab = Get-NetIPAddress -AddressFamily IPv4 -IPAddress $v4
$nic = Get-NetAdapter -InterfaceIndex $lab.InterfaceIndex
$up = @(Get-NetAdapter | Where-Object Status -eq 'Up')
if ($up.Count -ne 1 -or $up[0].ifIndex -ne $nic.ifIndex) {
    throw 'Expected the existing private lab adapter as the only connected adapter.'
}
$defaults = @(Get-NetRoute -PolicyStore ActiveStore | Where-Object DestinationPrefix -In '0.0.0.0/0','::/0')
$unexpected = @($defaults | Where-Object {
    $expectedHop = if ($_.DestinationPrefix -eq '::/0') { $v6Origin } else { $v4Origin }
    $origin -or $_.InterfaceIndex -ne $nic.ifIndex -or $_.NextHop -ne $expectedHop
})
if ($unexpected.Count -gt 0) {
    $unexpected | Format-Table DestinationPrefix,NextHop,InterfaceAlias
    throw 'The lab has an unexpected default route. Check the private switch first.'
}

if ($task -like 'Run-Phase2-*') {
    if (@($defaults | Where-Object DestinationPrefix -eq '::/0').Count -ne 1) {
        throw 'Run Setup-Phase2-Extra-Client.cmd first.'
    }
    $labRoot = 'C:\YunxianLab'
    $repo = Join-Path $labRoot 'ProxApp'
    $remaining = $task -eq 'Run-Phase2-DNS-AB-Remaining'
    $dnsAb = $task -like 'Run-Phase2-DNS-AB*'
    $supplement = Join-Path $labRoot $(if ($remaining) { 'Phase2DnsABRemaining' } elseif ($dnsAb) { 'Phase2DnsAB' } else { 'Phase2Supplement' })
    $archive = Join-Path $labRoot $(if ($remaining) { 'phase2-dns-ab-remaining-client.zip' } elseif ($dnsAb) { 'phase2-dns-ab-client.zip' } else { 'phase2-supplement-client.zip' })
    if (-not (Test-Path -LiteralPath $archive -PathType Leaf)) {
        throw "Missing supplementary test archive: $archive"
    }
    Expand-Archive -LiteralPath $archive -DestinationPath $supplement -Force
    $env:FLUTTER_ROOT = Join-Path $repo '.flutter-sdk\flutter'
    $env:PUB_CACHE = Join-Path $repo '.flutter-sdk\pub-cache'
    $env:PUB_HOSTED_URL = 'https://pub.flutter-io.cn'
    $dart = Join-Path $env:FLUTTER_ROOT 'bin\cache\dart-sdk\bin\dart.exe'
    $driver = Join-Path $supplement 'phase2_acceptance.dart'
    $peer = Join-Path $supplement 'wg-peer-supplement.exe'
    Set-Location -LiteralPath (Join-Path $repo 'client')
    foreach ($required in @($dart,$driver,$peer,'.dart_tool\package_config.json','build\windows\x64\runner\Release\core\mihomo.exe')) {
        if (-not (Test-Path -LiteralPath $required -PathType Leaf)) { throw "Missing prerequisite: $required" }
    }
    $packages = '.dart_tool/package_config.json'
    $mode = '--supplement-data-plane'
    $report = '..\tool\phase2_supplement_report.json'
    if ($dnsAb) {
        if (-not (Test-Path -LiteralPath (Join-Path $supplement 'lib\infrastructure\mihomo\mihomo_config.dart') -PathType Leaf)) {
            throw 'Missing updated Yunxian source in the DNS A/B bundle.'
        }
        $config = Get-Content -LiteralPath $packages -Raw | ConvertFrom-Json
        $yunxian = @($config.packages | Where-Object name -eq 'yunxian')
        if ($yunxian.Count -ne 1) { throw 'Invalid Yunxian package entry. Run flutter pub get --offline again.' }
        $yunxian[0].rootUri = [Uri]::new($supplement + '\').AbsoluteUri
        # Keep this file alongside the original so other relative URIs keep working.
        $packages = '.dart_tool/phase2_dns_ab_package_config.json'
        $json = $config | ConvertTo-Json -Depth 30
        [IO.File]::WriteAllText((Join-Path (Get-Location).Path $packages), $json, [Text.UTF8Encoding]::new($false))
        $mode = '--strict-route-ab'
        $report = '..\tool\phase2_dns_strict_route_ab_report.json'
        if ($remaining) {
            $mode = '--strict-route-ab-remaining'
            $report = '..\tool\phase2_dns_strict_route_ab_remaining_report.json'
        }
    }
    & $dart "--packages=$packages" $driver $mode '--core=build\windows\x64\runner\Release\core' "--peer=$peer" "--report=$report"
    exit $LASTEXITCODE
}

function Add-LabIPv6([string]$address, [int]$prefix, [bool]$skipAsSource) {
    $existing = @(Get-NetIPAddress -AddressFamily IPv6 -IPAddress $address -ErrorAction SilentlyContinue)
    if ($existing.Count -gt 0) {
        if ($existing.Count -ne 1 -or $existing[0].InterfaceIndex -ne $nic.ifIndex -or $existing[0].PrefixLength -ne $prefix) {
            throw "Address $address already uses a different adapter or prefix."
        }
        return
    }
    New-NetIPAddress -InterfaceIndex $nic.ifIndex -IPAddress $address -PrefixLength $prefix -SkipAsSource $skipAsSource | Out-Null
}

if ($origin) {
    Add-LabIPv6 $v6Origin 64 $false
    Add-LabIPv6 $target 128 $true
    $rules = @(
        @{Name='Yunxian-Phase2-Extra-TCP'; Protocol='TCP'; LocalPort=8080; LocalAddress=@($v4Origin,'198.51.100.2',$target); RemoteAddress=@($v4Client,$v6Client)},
        @{Name='Yunxian-Phase2-Extra-UDP'; Protocol='UDP'; LocalPort=18082; LocalAddress=@('198.51.100.2',$target); RemoteAddress=@($v4Client,$v6Client)},
        @{Name='Yunxian-Phase2-Extra-DNS'; Protocol='UDP'; LocalPort=53; LocalAddress='198.51.100.2'; RemoteAddress=$v4Client},
        @{Name='Yunxian-Phase2-Extra-DNS-TCP'; Protocol='TCP'; LocalPort=53; LocalAddress='198.51.100.2'; RemoteAddress=$v4Client}
    )
    foreach ($rule in $rules) {
        if (-not (Get-NetFirewallRule -Name $rule.Name -ErrorAction SilentlyContinue)) {
            New-NetFirewallRule @rule -DisplayName $rule.Name -Direction Inbound -Action Allow -InterfaceAlias $nic.Name | Out-Null
        }
    }
    $expected = @($v6Origin,$target)
} else {
    Add-LabIPv6 $v6Client 64 $false
    if (-not ($defaults | Where-Object DestinationPrefix -eq '::/0')) {
        New-NetRoute -InterfaceIndex $nic.ifIndex -DestinationPrefix '::/0' -NextHop $v6Origin | Out-Null
    }
    Set-DnsClientServerAddress -InterfaceIndex $nic.ifIndex -ServerAddresses '198.51.100.2'
    $expected = @($v6Client)
}

for ($i = 0; $i -lt 15; $i++) {
    $ready = @(Get-NetIPAddress -InterfaceIndex $nic.ifIndex -AddressFamily IPv6 |
        Where-Object { $_.IPAddress -in $expected -and $_.AddressState -eq 'Preferred' })
    if ($ready.Count -eq $expected.Count) { break }
    Start-Sleep -Seconds 1
}
$ready | Format-Table IPAddress,PrefixLength,AddressState
if ($ready.Count -ne $expected.Count) { throw 'Some lab IPv6 addresses did not reach Preferred state.' }
Write-Host 'LAB_SUPPLEMENT_NETWORK_READY' -ForegroundColor Green
