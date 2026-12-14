#Requires -Version 7.2
<#
.SYNOPSIS
  S01 verify - shows that the primary gateway is failing for on-prem, Front Door serves from Central US,
  and that the dr-lab-* alert fired.
#>
[CmdletBinding()]
param([int]$Minutes = 15)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
Write-ScenarioBanner -Id 'S01' -Title 'APIM region outage (East US 2)' -Action 'verify' `
    -Simulates 'Primary APIM unreachable.' -Expected 'Internal probes fail, internet served by Central US, alert fired, agent investigation started.'

$st = Get-ScenarioState 'S01'
Write-Info "Injection mode: $(if ($st['mode']) { $st['mode'] } else { 'unknown (inject.ps1 not run?)' })"
if ($o['chaos_experiment_id']) {
    $e = Get-ChaosLatestExecution $o['chaos_experiment_id']
    if ($e) { Write-Info "Chaos latest execution: $($e['properties']['status']) (started $($e['properties']['startedAt']))" }
}
$rule = Get-NsgRule $o['rg_primary'] $o['apim_primary_nsg'] $script:ChaosRuleName
if ($rule) { Write-Ok "NSG rule $($rule['name']) present ($($rule['access']), priority $($rule['priority']))" } else { Write-Warn2 "NSG rule $script:ChaosRuleName not (yet) present on $($o['apim_primary_nsg'])" }

Write-Step "ApiProbe_CL (last $Minutes min)"
$rows = @(Get-ProbeSummary $o $Minutes)
$rows | ForEach-Object { [pscustomobject]$_ } | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
$failing = @($rows | Where-Object { [int]$_['Failed'] -gt 0 })
if ($failing.Count) { Write-Ok "Internal probe failures observed: $(($failing | ForEach-Object { "$($_['Target'])=$($_['Failed'])" }) -join ', ')" }
else { Write-Warn2 'No probe failures yet (ingestion lag is 2-5 min).' }

if ($o['frontdoor_endpoint_hostname']) {
    Write-Step 'Internet path'
    & (Join-Path $PSScriptRoot '..\..\scripts\call-api.ps1') -Path internet -Count 3 -IntervalSeconds 2
    Write-Info 'Expected: x-apim-region = Central US once Front Door marks agw-eus2 unhealthy.'
}

Write-Step 'Fired alerts (last hour)'
$alerts = @(Get-FiredAlerts)
if ($alerts.Count) { $alerts | Format-Table -AutoSize | Out-String -Width 200 | Write-Host; Write-Ok "$($alerts.Count) dr-lab-* alert(s) fired" }
else { Write-Warn2 'No dr-lab-* alert fired yet (evaluation every 5 min).' }
