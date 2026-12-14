#Requires -Version 7.2
<#
.SYNOPSIS
  S05 verify - on-prem calls fail until DNS is swapped, DNS still resolves through the Central US resolver,
  internet traffic is served from Central US.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
. "$PSScriptRoot\..\..\scripts\lib\runbook.ps1"
$o = Get-LabOutputs
Write-ScenarioBanner -Id 'S05' -Title 'Full region failure (East US 2)' -Action 'verify' -Simulates 'Region down.' `
    -Expected 'Internal calls fail while api -> primary IP; after the DR agent''s failover they succeed from Central US.'

$apiHost = Get-RequiredOutput $o 'api_hostname'
$dnsIp = Get-DnsRecordIp $o
$state = if ($dnsIp -eq $o['apim_dr_private_ip']) { 'DR (failed over)' } elseif ($dnsIp -eq $o['apim_primary_private_ip']) { 'primary (not failed over yet)' } else { 'unknown' }
Write-Info "Private DNS api -> $dnsIp [$state]"

Write-Step 'On-prem VM: DNS resolution + internal call'
$script = "echo '##RESOLVECTL-BEGIN'; resolvectl query $apiHost 2>&1 | head -n 5; echo '##RESOLVECTL-END'`n" +
(New-VmApiCallScript -Url "https://$apiHost/orders-api/orders" -Audience $o['api_audience'] -Count 3 -IntervalSeconds 2 -TimeoutSeconds 8)
$vm = Get-OnPremVmTarget $o
$out = Invoke-VmRunCommand @vm -Script $script
$lines = $out -split "`r?`n"
$b = [array]::IndexOf($lines, '##RESOLVECTL-BEGIN'); $e = [array]::IndexOf($lines, '##RESOLVECTL-END')
if ($b -ge 0 -and $e -gt $b) { $lines[($b + 1)..($e - 1)] | Where-Object { $_ } | ForEach-Object { Write-Info "  $_" } }
$calls = @(ConvertFrom-VmApiCallOutput $out)
$calls | ForEach-Object { [pscustomobject]$_ } | Format-Table i, status, ms, apim, backend, ip, err -AutoSize | Out-String -Width 200 | Write-Host
$ok = @($calls | Where-Object { $_.status -eq 200 }).Count
if ($dnsIp -eq $o['apim_primary_private_ip']) {
    if ($ok -eq 0) { Write-Ok 'Internal calls fail as expected (DNS still points to East US 2). Expected: sre-dr-cus proposes the failover runbook.' }
    else { Write-Warn2 "$ok internal call(s) still succeed - fault not fully effective yet?" }
} elseif ($ok -gt 0) { Write-Ok "Failed over: $ok/$($calls.Count) internal calls OK via Central US" }
else { Write-Warn2 'DNS points to DR but calls still fail (TTL/cache or DR not warmed?).' }

if ($o['frontdoor_endpoint_hostname']) {
    Write-Step 'Internet path'
    & (Join-Path $PSScriptRoot '..\..\scripts\call-api.ps1') -Path internet -Count 3 -IntervalSeconds 2
    Write-Info 'Expected: x-apim-region = Central US.'
}

Write-Step 'Fired alerts (last hour)'
$alerts = @(Get-FiredAlerts)
if ($alerts.Count) { $alerts | Format-Table -AutoSize | Out-String -Width 200 | Write-Host } else { Write-Warn2 'No dr-lab-* alert fired yet.' }
