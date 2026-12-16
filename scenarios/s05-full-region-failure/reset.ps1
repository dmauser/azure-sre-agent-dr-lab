#Requires -Version 7.2
<#
.SYNOPSIS
  S05 reset - re-enables the peerings, removes the Front Door deny rule, resets S01 and S02.
  Does not fail back; run ./scripts/failback.ps1 (or ./scripts/reset-lab.ps1) afterwards.
#>
[CmdletBinding()]
param([switch]$WhatIf)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
Write-ScenarioBanner -Id 'S05' -Title 'Full region failure (East US 2)' -Action 'reset' -Simulates 'East US 2 recovers.' `
    -Expected 'Primary healthy again; the agent can propose failback. The sre-dr-cus -> sre-ops-eus2 A2A link is re-enabled if -OpsAgentDown disabled it.'

if ($WhatIf) {
    Write-Info 'WhatIf: peerings allowVirtualNetworkAccess=true'
    Write-Info "WhatIf: delete $script:FrontDoorDenyRuleName from $($o['agw_primary_nsg'])"
    & (Join-Path $PSScriptRoot '..\s01-apim-region-outage\reset.ps1') -WhatIf
    & (Join-Path $PSScriptRoot '..\s02-service-health-advisory\reset.ps1') -WhatIf
    Write-Info 'WhatIf: A2A sre-dr-cus -> sre-ops-eus2 Enabled'
    return
}
Set-PeeringAccess $o $true
if ($o['agw_primary_nsg']) { Remove-NsgRuleIfExists $o['rg_primary'] $o['agw_primary_nsg'] $script:FrontDoorDenyRuleName }
& (Join-Path $PSScriptRoot '..\s01-apim-region-outage\reset.ps1')
& (Join-Path $PSScriptRoot '..\s02-service-health-advisory\reset.ps1')
Set-ScenarioState 'S05' @{ resetAt = (Get-Date).ToUniversalTime().ToString('o') }
if ($o['sre_ops_agent_endpoint']) {
    try { & (Join-Path $PSScriptRoot '..\..\scripts\set-a2a-connection.ps1') -Link drToOps -State Enabled }
    catch { Write-Warn2 "Could not re-enable A2A sre-dr-cus -> sre-ops-eus2: $_ (run ./scripts/set-a2a-connection.ps1 -Link drToOps -State Enabled)" }
}
Write-Ok 'S05 reset. Run ./scripts/failback.ps1 if a failover was executed.'
