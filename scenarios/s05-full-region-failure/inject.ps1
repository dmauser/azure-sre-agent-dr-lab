#Requires -Version 7.2
<#
.SYNOPSIS
  S05 inject - full East US 2 region failure (combined faults).

.DESCRIPTION
  1. Disables virtual network access on both on-prem <-> primary peerings (ExpressRoute/VPN path to East US 2 lost).
  2. NSG rule 's05-deny-frontdoor' (priority 100, Deny from AzureFrontDoor.Backend) on the primary App Gateway NSG.
  3. S01 fault in script mode (NSG deny on the primary APIM subnet).
  4. S02 simulated Service Health incident for East US 2.
  5. The East US 2 SRE agent (sre-ops-eus2) is unavailable. Default: narrated (it stays reachable over A2A and
     the DR agent decides whether to consult it). -OpsAgentDown makes it real: the ops agent's incoming A2A
     connection for sre-dr-cus is disabled (scripts/set-a2a-connection.ps1), so an A2A call from the DR agent is
     refused. reset.ps1 re-enables it.

.PARAMETER OpsAgentDown
  Disable the sre-dr-cus -> sre-ops-eus2 A2A link for the duration of the scenario.
#>
[CmdletBinding()]
param([switch]$WhatIf, [switch]$OpsAgentDown)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
Write-ScenarioBanner -Id 'S05' -Title 'Full region failure (East US 2)' -Action 'inject' `
    -Simulates 'East US 2 is lost: no network path from on-prem, the primary gateway and App Gateway are unreachable, Azure posts a Service Health incident, and the East US 2 agent itself is unavailable.' `
    -Expected 'sre-dr-cus (hosted in Central US) detects the outage from probes/alerts, confirms DR readiness, and proposes the full failover runbook (scale DR, DNS api -> DR IP, verify). Front Door already serves internet traffic from Central US.'

$s01 = Join-Path $PSScriptRoot '..\s01-apim-region-outage\inject.ps1'
$s02 = Join-Path $PSScriptRoot '..\s02-service-health-advisory\inject.ps1'
if ($WhatIf) {
    Write-Info "WhatIf: peerings $($o['peering_onprem_to_primary']) / $($o['peering_primary_to_onprem']) allowVirtualNetworkAccess=false"
    Write-Info "WhatIf: NSG rule $script:FrontDoorDenyRuleName on $($o['agw_primary_nsg']) (Deny from AzureFrontDoor.Backend)"
    & $s01 -UseScript -WhatIf
    & $s02 -WhatIf
    if ($OpsAgentDown) { & (Join-Path $PSScriptRoot '..\..\scripts\set-a2a-connection.ps1') -Link drToOps -State Disabled -WhatIf }
    return
}

Write-Step '1. Cut on-prem <-> East US 2 peerings'
Test-AlertRearmed 'dr-lab-internet-origin-degraded' | Out-Null
Set-PeeringAccess $o $false

Write-Step '2. Block Front Door -> primary App Gateway'
if ($o['agw_primary_nsg']) {
    Add-NsgDenyRule -ResourceGroup $o['rg_primary'] -Nsg $o['agw_primary_nsg'] -Name $script:FrontDoorDenyRuleName `
        -SourcePrefixes @('AzureFrontDoor.Backend') -Priority 100 -Description 'DR lab S05: Front Door cannot reach East US 2'
} else { Write-Warn2 'agw_primary_nsg output empty (internet ingress disabled); skipping.' }

Write-Step '3. Primary APIM unreachable (S01, script mode)'
& $s01 -UseScript

Write-Step '4. Service Health incident (S02)'
& $s02

$injectedAt = (Get-Date).ToUniversalTime().ToString('o')
Set-ScenarioState 'S05' @{ injectedAt = $injectedAt }

Write-Step '5. East US 2 SRE agent (sre-ops-eus2) unavailable'
if ($OpsAgentDown) {
    if ($o['sre_ops_agent_endpoint']) {
        & (Join-Path $PSScriptRoot '..\..\scripts\set-a2a-connection.ps1') -Link drToOps -State Disabled
        Set-ScenarioState 'S05' @{ injectedAt = $injectedAt; opsAgentDown = $true }
    } else { Write-Warn2 'SRE agents not deployed; nothing to disable.' }
} else {
    Write-Info  'Narrated: sre-ops-eus2 stays reachable over A2A. Drive the incident from sre-dr-cus only (Central US).'
    Write-Info  'Re-run with -OpsAgentDown to make the DR agent''s A2A call to sre-ops-eus2 really fail.'
}
Write-Ok 'S05 injected. Wait 5-10 minutes, then run ./scenarios/s05-full-region-failure/verify.ps1'
