#Requires -Version 7.2
<#
.SYNOPSIS
  S02 reset - posts a 'Resolved' SimulatedServiceHealth_CL row with the same TrackingId.
#>
[CmdletBinding()]
param([switch]$WhatIf)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
Write-ScenarioBanner -Id 'S02' -Title 'Service Health advisory (East US 2)' -Action 'reset' -Simulates 'Azure marks the incident resolved.' -Expected 'Alert resolves; agent can recommend failback.'

$st = Get-ScenarioState 'S02'
# Source of truth is the workspace, not local state: the inject may have come from the Scenario Controller or another machine.
$q = @'
SimulatedServiceHealth_CL
| where TimeGenerated > ago(1d)
| summarize arg_max(TimeGenerated, Status, Region, Title) by TrackingId
| where Status == 'Active'
'@
$active = @(Invoke-LawQuery -WorkspaceId (Get-RequiredOutput $o 'law_customer_id') -Query $q -Timespan 'P1D' | ForEach-Object { [string]$_['TrackingId'] })
if ($st['trackingId'] -and $st['status'] -eq 'Active' -and $active -notcontains $st['trackingId']) { $active += [string]$st['trackingId'] }  # ingestion lag
$active = @($active | Where-Object { $_ } | Select-Object -Unique)
if (-not $active.Count) { Write-Ok 'No active simulated Service Health incident.'; return }
if ($WhatIf) { Write-Info "WhatIf: ingest Resolved rows for TrackingId $($active -join ', ')"; return }
foreach ($id in $active) {
    Send-SimulatedServiceHealth -Outputs $o -TrackingId $id -Status 'Resolved' `
        -Title 'Service degradation - API Management - East US 2' -Description 'Mitigated. Engineers confirmed the issue is resolved. (SIMULATED for the Contoso DR lab)'
}
$st['status'] = 'Resolved'; $st['resolvedAt'] = (Get-Date).ToUniversalTime().ToString('o')
Set-ScenarioState 'S02' $st
Write-Ok "Resolved row sent for $($active -join ', ')."
Write-Info 'dr-lab-service-health-eastus2 resolves on its next clean evaluations; the alert is left open for the DR agent to propose failback (reset-lab.ps1 closes it).'
