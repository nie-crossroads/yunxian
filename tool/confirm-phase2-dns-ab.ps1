param(
    [string]$PriorReport = (Join-Path $PSScriptRoot 'phase2_dns_strict_route_ab_report.json'),
    [string]$RemainingReport = (Join-Path $env:USERPROFILE 'Downloads\phase2_dns_strict_route_ab_remaining_report.json')
)

$ErrorActionPreference = 'Stop'
$prior = Get-Content -LiteralPath $PriorReport -Raw | ConvertFrom-Json
$remaining = Get-Content -LiteralPath $RemainingReport -Raw | ConvertFrom-Json
foreach ($report in @($prior, $remaining)) {
    if ($report.schema -ne 1 -or $report.phase -ne 2 -or
        $report.environment.admin -ne $true -or $report.environment.liveDataPlane -ne $true -or
        $report.environment.supplementDataPlane -ne $true -or $report.environment.strictRouteAb -ne $true) {
        throw 'Both inputs must be phase-2 DNS A/B reports from the elevated VM lab.'
    }
}
if ([string]::IsNullOrWhiteSpace($prior.environment.coreSha256) -or
    $prior.environment.coreSha256 -ne $remaining.environment.coreSha256) {
    throw 'The two reports must use the same pinned Mihomo binary.'
}
if ($remaining.environment.strictRouteAbScope -ne 'rule-global' -or
    $remaining.environment.isolatedWireGuardPeer -ne $true) {
    throw 'The second input must be the new rule/global rerun report.'
}

function Test-Check($report, [string]$id, [string]$detailPattern = '') {
    $entries = @($report.checks | Where-Object id -eq $id)
    return ($entries.Count -eq 1 -and $entries[0].passed -eq $true -and
        ($detailPattern -eq '' -or $entries[0].detail -match $detailPattern))
}

$passed = 0
foreach ($mode in 'rule', 'global', 'direct') {
    $report = if ($mode -eq 'direct') { $prior } else { $remaining }
    foreach ($entry in 'tun-only', 'dual') {
        $label = "$entry.$mode"
        $off = Test-Check $report "dns-ab.off.$label" '^strict-route=false; answer=198\.18\.\d+\.\d+; sentinel-hits=[1-9]\d*$'
        $on = Test-Check $report "dns-ab.on.$label" '^strict-route=true; answer=198\.18\.\d+\.\d+; sentinel-hits=0$'
        $restoreOff = Test-Check $report "dns-ab.restore.off.$label"
        $restoreOn = Test-Check $report "dns-ab.restore.on.$label"
        $exitOff = $mode -eq 'direct' -or (Test-Check $report "dns-ab.exit.off.$label" 'health-requests=[1-9]\d*;')
        $exitOn = $mode -eq 'direct' -or (Test-Check $report "dns-ab.exit.on.$label" 'health-requests=[1-9]\d*;')
        $ok = $off -and $on -and $restoreOff -and $restoreOn -and $exitOff -and $exitOn
        if ($ok) { $passed++ }
        $status = if ($ok) { 'PASS' } else { 'FAIL' }
        Write-Host "[$status] $label off=$off on=$on restore_off=$restoreOff restore_on=$restoreOn exit_off=$exitOff exit_on=$exitOn"
    }
}

$summary = $remaining.dnsStrictRouteComparison
if ($passed -ne 6 -or $summary.expectedPairs -ne 4 -or $summary.offReproduced -ne 4 -or
    $summary.onPassed -ne 4 -or $summary.restored -ne 8 -or
    $summary.complete -ne $true -or $remaining.failed -ne 0) {
    throw "DNS A/B $passed/6 pairs passed. The rerun also requires 4/4 off, 4/4 on, 8/8 restored and zero failed checks."
}
Write-Host 'DNS A/B 6/6 PASS' -ForegroundColor Green
