#Requires -Version 7.2
<#
.SYNOPSIS
  S02 inject - simulated Azure Service Health incident for East US 2.

.DESCRIPTION
  Real Service Health events cannot be generated on demand, so the lab ingests an equivalent row into
  SimulatedServiceHealth_CL (Logs Ingestion API through the DCE/DCR). The TrackingId is saved in
  .lab-state.json so reset.ps1 can post the matching 'Resolved' row.
#>
[CmdletBinding()]
param([switch]$WhatIf)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
Write-ScenarioBanner -Id 'S02' -Title 'Service Health advisory (East US 2)' -Action 'inject' `
    -Simulates 'Azure publishes a Service Health incident: API Management, Container Apps and Virtual Network degraded in East US 2.' `
    -Expected 'The service-health alert fires -> sre-dr-cus correlates it with probe/gateway health, checks DR readiness (api-cus, DR Container App), and recommends a pre-emptive failover decision to the on-call (no automatic change).'

$existing = Get-ScenarioState 'S02'
$trackingId = if ($existing['trackingId'] -and $existing['status'] -eq 'Active') { $existing['trackingId'] } else {
    '{0}-{1}' -f (Get-Random -Minimum 100 -Maximum 999), (-join ((65..90) | Get-Random -Count 3 | ForEach-Object { [char]$_ }))
}
$title = 'Service degradation - API Management - East US 2'
$description = 'Starting at {0:u} customers using API Management, Container Apps and Virtual Network in East US 2 may experience intermittent failures or timeouts reaching their resources. Engineers are investigating. (SIMULATED for the Contoso DR lab)' -f (Get-Date).ToUniversalTime()

if ($WhatIf) { Write-Info "WhatIf: ingest Active row TrackingId=$trackingId title='$title'"; return }
Test-AlertRearmed 'dr-lab-service-health' | Out-Null
Send-SimulatedServiceHealth -Outputs $o -TrackingId $trackingId -Status 'Active' -Title $title -Description $description
Set-ScenarioState 'S02' @{ trackingId = $trackingId; status = 'Active'; injectedAt = (Get-Date).ToUniversalTime().ToString('o') }
Write-Ok "Service Health row sent (TrackingId $trackingId). Rows appear in ~2-5 min; then run verify.ps1."
