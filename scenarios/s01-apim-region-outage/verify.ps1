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
$rows = @(Get-ProbeSummary $o $Minutes | Where-Object { $_['Target'] -in 'internal', 'internet' })
$rows | ForEach-Object { [pscustomobject]$_ } | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
$failing = @($rows | Where-Object { [int]$_['RegionalFail'] -gt 0 })
if ($failing.Count) { Write-Ok "Regional probe failures (no backend answer) observed: $(($failing | ForEach-Object { "$($_['Target'])=$($_['RegionalFail'])" }) -join ', ')" }
else { Write-Warn2 'No probe failures yet (ingestion lag is 2-5 min).' }

if ($o['frontdoor_endpoint_hostname']) {
    Write-Step 'Internet path'
    & (Join-Path $PSScriptRoot '..\..\scripts\call-api.ps1') -Path internet -Count 3 -IntervalSeconds 2
    Write-Info 'Expected: x-apim-region = Central US once Front Door marks agw-eus2 unhealthy.'
    Write-Info 'Front Door keeps origin health per edge POP: a POP can still return 502 (Application Gateway) for 5-8 min after inject while others have moved.'

    Write-Step 'Front Door origin per edge POP (FrontDoorAccessLog, last 5 min)'
    $q = @'
AzureDiagnostics
| where TimeGenerated > ago(5m) and Category == "FrontDoorAccessLog"
| extend Origin = case(originName_s has "eus2", "agw-eus2", originName_s has "cus", "agw-cus", "-")
| summarize Requests = count(), Errors5xx = countif(toint(httpStatusCode_s) >= 500), LastSeen = max(TimeGenerated) by Pop = pop_s, Origin
| order by Pop asc, Origin asc
'@
    $pops = @()
    try { $pops = @(Invoke-LawQuery -WorkspaceId $o['law_customer_id'] -Query $q) } catch { Write-Warn2 "FrontDoorAccessLog query failed: $($_.Exception.Message)" }
    if ($pops.Count) {
        $pops | ForEach-Object { [pscustomobject]@{ Pop = $_['Pop']; Origin = $_['Origin']; Requests = $_['Requests']; Errors5xx = $_['Errors5xx']; LastSeen = Format-LabUtc $_['LastSeen'] } } |
            Format-Table -AutoSize | Out-String -Width 200 | Write-Host
        $onPrimary = @($pops | Where-Object { $_['Origin'] -eq 'agw-eus2' } | ForEach-Object { $_['Pop'] } | Sort-Object -Unique)
        if ($onPrimary.Count) { Write-Info "POP(s) still sending some traffic to agw-eus2 in this window: $($onPrimary -join ', ') (converging; re-run in a few minutes)." }
        else { Write-Ok 'Every edge POP in the window is served by agw-cus (Central US).' }
    } else { Write-Info 'No Front Door access logs in the last 5 min (ingestion lag 2-5 min).' }
}

Write-Step 'Fired alerts (last hour)'
$alerts = @(Get-FiredAlerts)
if ($alerts.Count) { $alerts | Format-Table -AutoSize | Out-String -Width 200 | Write-Host; Write-Ok "$($alerts.Count) dr-lab-* alert(s) in the last hour, $(@($alerts | Where-Object Condition -eq 'Fired').Count) still Fired" }
else { Write-Warn2 'No dr-lab-* alert fired yet (evaluation every 5 min).' }
