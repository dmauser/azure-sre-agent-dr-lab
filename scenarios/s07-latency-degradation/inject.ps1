#Requires -Version 7.2
<#
.SYNOPSIS
  S07 inject - latency degradation in East US 2: orders-api answers /orders and /orders/{id} ~2 s slower.
  In-region incident for the ops agent; every call still returns 200, so the DR alerts stay quiet.
#>
[CmdletBinding()]
param([int]$LatencyMs = 2000, [int]$LoadMinutes = 30, [switch]$NoLoad, [switch]$WhatIf)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
$app = if ($o['aca_app_name']) { $o['aca_app_name'] } else { 'orders-api' }
Write-ScenarioBanner -Id 'S07' -Title 'Latency degradation (East US 2)' -Action 'inject' `
    -Simulates "A slow dependency adds ~$LatencyMs ms to every Orders API call in East US 2. Availability is 100%; users feel it." `
    -Expected 'app-lab-orders-latency-eus2 fires -> sre-ops-eus2 shows p95 per operation from APIM gateway logs, locates the time in the backend (not APIM), and proposes a rollback/restart. Not a failover trigger; if asked, the DR agent says the region is healthy.'

if ($WhatIf) { Write-Info "WhatIf: az containerapp update -n $app -g $($o['rg_primary']) --set-env-vars FAULT_LATENCY_MS=$LatencyMs"; return }
Test-ApprovalGate $o | Out-Null
Test-AlertRearmed 'app-lab-orders-latency-eus2' | Out-Null
Set-ScenarioState 'S07' @{ latencyMs = $LatencyMs; previousVersion = (Get-AcaEnvValue $o['rg_primary'] $app 'APP_VERSION'); injectedAt = (Get-Date).ToUniversalTime().ToString('o') }
$prevRev = Start-AcaEnvUpdate $o $app @("FAULT_LATENCY_MS=$LatencyMs")
if (-not $NoLoad) { Start-VmLoad $o -Minutes $LoadMinutes }
if ($prevRev) { Wait-AcaRevisionReady $o['rg_primary'] $app $prevRev | Out-Null }
Write-Ok "Primary orders-api: FAULT_LATENCY_MS=$LatencyMs (new revision)"
Write-Info 'Expect app-lab-orders-latency-eus2 in ~5-12 min. Escalation variant: run s01 inject while this is active (see docs).'
