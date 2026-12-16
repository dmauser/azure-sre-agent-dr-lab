#Requires -Version 7.2
<#
.SYNOPSIS
  S05 inject - full East US 2 region failure (combined faults).

.DESCRIPTION
  1. Disables virtual network access on both on-prem <-> primary peerings (ExpressRoute/VPN path to East US 2 lost).
  2. NSG rule 's05-deny-frontdoor' (priority 100, Deny from AzureFrontDoor.Backend) on the primary App Gateway NSG.
  3. S01 fault in script mode (NSG deny on the primary APIM subnet).
  4. S02 simulated Service Health incident for East US 2.
  5. Manual step: treat the East US 2 SRE agent (sre-ops-eus2) as unavailable.
#>
[CmdletBinding()]
param([switch]$WhatIf)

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

Set-ScenarioState 'S05' @{ injectedAt = (Get-Date).ToUniversalTime().ToString('o') }

Write-Step '5. MANUAL STEP - treat sre-ops-eus2 as unavailable'
Write-Warn2 'The East US 2 agent is assumed lost together with the region. In sre.azure.com:'
Write-Info  '  - open sre-ops-eus2 > Builder > Incident filters / scheduled tasks and disable them (or simply do not use it)'
Write-Info  '  - drive the incident from sre-dr-cus only (Central US)'
Write-Ok 'S05 injected. Wait 5-10 minutes, then run ./scenarios/s05-full-region-failure/verify.ps1'
