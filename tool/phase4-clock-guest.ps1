param(
    [Parameter(Mandatory)][string] $HostUuid,
    [Parameter(Mandatory)][string] $Root
)

$ErrorActionPreference = 'Stop'
$system = Get-CimInstance Win32_ComputerSystem
$guestUuid = (Get-CimInstance Win32_ComputerSystemProduct).UUID
if ($system.Manufacturer -ne 'Microsoft Corporation' -or $system.Model -ne 'Virtual Machine' -or
    !$guestUuid -or !$HostUuid -or $guestUuid -eq $HostUuid) {
    throw 'Run this only on the isolated Hyper-V test guest.'
}
if ((Get-Service vmictimesync).Status -eq 'Running') {
    throw 'Disable the test VM Time Synchronization integration service before running the acceptance test.'
}

$originalZone = (Get-TimeZone).Id
$originalUtc = [DateTime]::UtcNow
$elapsed = [Diagnostics.Stopwatch]::StartNew()
$windowsTimeWasRunning = (Get-Service W32Time).Status -eq 'Running'
$changedClock = $false
$changedZone = $false
$cleanup = [ordered]@{ originalZone = $originalZone }
$reportPath = Join-Path $Root 'report.json'
try {
    if ($windowsTimeWasRunning) { Stop-Service W32Time -ErrorAction Stop }
    Set-TimeZone -Id 'Dateline Standard Time'
    $changedZone = $true
    [TimeZoneInfo]::ClearCachedData()
    $nearMidnight = (Get-Date).Date.AddDays(1).AddSeconds(-32)
    Set-Date -Date $nearMidnight | Out-Null
    $changedClock = $true
    $env:YUNXIAN_U43_HYPERV_GUEST = 'verified'
    & (Join-Path $Root 'u4-3.exe') (Join-Path $Root 'core') (Join-Path $Root 'app-data') $reportPath |
        Tee-Object -FilePath (Join-Path $Root 'native.log')
    $cleanup.testExit = $LASTEXITCODE
} catch {
    $cleanup.error = $_.Exception.Message
} finally {
    if ($changedZone) {
        try { Set-TimeZone -Id $originalZone } catch { $cleanup.restoreZoneError = $_.Exception.Message }
    }
    if ($changedClock) {
        try {
            [TimeZoneInfo]::ClearCachedData()
            Set-Date -Date ($originalUtc.Add($elapsed.Elapsed).ToLocalTime()) | Out-Null
        } catch { $cleanup.restoreClockError = $_.Exception.Message }
    }
    if ($windowsTimeWasRunning) {
        try { Start-Service W32Time } catch { $cleanup.restoreTimeServiceError = $_.Exception.Message }
    }
    $cleanup.restoredZone = (Get-TimeZone).Id
    $cleanup.clockDifferenceSeconds = [Math]::Abs(([DateTime]::UtcNow - $originalUtc.Add($elapsed.Elapsed)).TotalSeconds)
    $cleanup.windowsTimeRunning = (Get-Service W32Time).Status -eq 'Running'
    $cleanup | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Root 'guest-cleanup.json') -Encoding utf8
}
