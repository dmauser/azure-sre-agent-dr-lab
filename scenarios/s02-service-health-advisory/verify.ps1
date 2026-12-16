#Requires -Version 7.2
<#
.SYNOPSIS
  S02 verify - shows the SimulatedServiceHealth_CL rows for the tracking id and the fired alert.
#>
[CmdletBinding()]
param([int]$Hours = 6)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
Write-ScenarioBanner -Id 'S02' -Title 'Service Health advisory (East US 2)' -Action 'verify' -Simulates 'Service Health incident row.' -Expected 'Row visible, alert fired, sre-dr-cus thread started.'

$st = Get-ScenarioState 'S02'
$filter = if ($st['trackingId']) { "| where TrackingId == '$($st['trackingId'])'" } else { '' }
$q = @"
SimulatedServiceHealth_CL
| where TimeGenerated > ago(${Hours}h)
$filter
| project TimeGenerated, TrackingId, Status, Severity, Region, Services, Title
| order by TimeGenerated desc
| take 20
"@
$rows = @(Invoke-LawQuery -WorkspaceId (Get-RequiredOutput $o 'law_customer_id') -Query $q -Timespan "PT${Hours}H")
if ($rows.Count) {
    $rows | ForEach-Object { [pscustomobject]$_ } | Format-Table -AutoSize | Out-String -Width 220 | Write-Host
    Write-Ok "$($rows.Count) row(s); latest status: $($rows[0]['Status'])"
} else { Write-Warn2 "No SimulatedServiceHealth_CL rows yet$(if ($st['trackingId']) { " for $($st['trackingId'])" }) (ingestion lag 2-5 min)." }

Write-Step 'Fired alerts (last hour)'
$alerts = @(Get-FiredAlerts)
if ($alerts.Count) { $alerts | Format-Table -AutoSize | Out-String -Width 200 | Write-Host; Write-Ok "$($alerts.Count) dr-lab-* alert(s) in the last hour, $(@($alerts | Where-Object Condition -eq 'Fired').Count) still Fired" }
else { Write-Warn2 'No dr-lab-* alert fired yet.' }
