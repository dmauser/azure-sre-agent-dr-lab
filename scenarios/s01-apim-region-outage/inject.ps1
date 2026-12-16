#Requires -Version 7.2
<#
.SYNOPSIS
  S01 inject - primary APIM regional outage (East US 2 gateway unreachable).

.DESCRIPTION
  Default: starts the Chaos Studio experiment (NSG deny rule fault on the primary APIM subnet NSG).
  -UseScript (or Chaos disabled): creates the NSG rule 'chaos-deny-apim-clients' (priority 100, Deny, from the
  on-prem range 10.0.0.0/16 and the primary AGW subnet 10.10.6.0/24) on the primary APIM NSG directly.
#>
[CmdletBinding()]
param([switch]$UseScript, [switch]$WhatIf)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
Write-ScenarioBanner -Id 'S01' -Title 'APIM region outage (East US 2)' -Action 'inject' `
    -Simulates 'The East US 2 APIM gateway stops answering on-prem and Front Door/App Gateway traffic.' `
    -Expected 'Alert dr-lab-* fires -> sre-dr-cus (incident owner) investigates, finds the primary gateway unreachable while api-cus is healthy, and proposes the DNS failover runbook (Review mode). Internet traffic is already served from Central US by Front Door.'

$useChaos = -not $UseScript -and [bool]$o['chaos_experiment_id']
if ($WhatIf) {
    if ($useChaos) { Write-Info "WhatIf: POST $($o['chaos_experiment_id'])/start" }
    else { Write-Info "WhatIf: create NSG rule $script:ChaosRuleName on $($o['apim_primary_nsg']) (Deny from $script:OnPremCidr, $script:PrimaryAgwSubnet)" }
    return
}
Test-AlertRearmed 'dr-lab-api-unreachable' | Out-Null

if ($useChaos) {
    Start-ChaosExperiment $o['chaos_experiment_id']
    Write-Info 'Chaos Studio adds the deny rule within ~1-2 min and removes it when the experiment ends or is cancelled.'
} else {
    Add-NsgDenyRule -ResourceGroup $o['rg_primary'] -Nsg $o['apim_primary_nsg'] -Name $script:ChaosRuleName `
        -SourcePrefixes @($script:OnPremCidr, $script:PrimaryAgwSubnet) -Priority 100 -Description 'DR lab S01: simulated APIM regional outage'
}
Set-ScenarioState 'S01' @{ mode = $(if ($useChaos) { 'chaos' } else { 'script' }); injectedAt = (Get-Date).ToUniversalTime().ToString('o') }
Write-Ok 'S01 injected. Give it 5-10 minutes, then run ./scenarios/s01-apim-region-outage/verify.ps1'
