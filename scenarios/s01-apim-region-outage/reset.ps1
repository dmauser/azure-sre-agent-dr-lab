#Requires -Version 7.2
<#
.SYNOPSIS
  S01 reset - cancels the Chaos experiment and deletes the 'chaos-deny-apim-clients' NSG rule if present.
  Does not fail back; run ./scripts/failback.ps1 if the agent (or you) failed over.
#>
[CmdletBinding()]
param([switch]$WhatIf)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
Write-ScenarioBanner -Id 'S01' -Title 'APIM region outage (East US 2)' -Action 'reset' -Simulates 'Restore primary APIM reachability.' -Expected 'Alert resolves; the agent can propose failback.'

if ($WhatIf) { Write-Info "WhatIf: cancel chaos experiment, delete $script:ChaosRuleName from $($o['apim_primary_nsg'])"; return }
if ($o['chaos_experiment_id']) { Stop-ChaosExperiment $o['chaos_experiment_id'] }
Remove-NsgRuleIfExists $o['rg_primary'] $o['apim_primary_nsg'] $script:ChaosRuleName
Set-ScenarioState 'S01' @{ resetAt = (Get-Date).ToUniversalTime().ToString('o') }
Write-Ok 'S01 reset. If DNS was failed over, run ./scripts/failback.ps1.'
Write-Info 'dr-lab-api-unreachable-* alerts are left open on purpose: the DR agent uses them to propose failback (reset-lab.ps1 closes them).'
