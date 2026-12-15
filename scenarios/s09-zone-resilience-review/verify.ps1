#Requires -Version 7.2
<#
.SYNOPSIS
  S09 verify - zone-resilience posture of the Orders API path in both regions (read-only).
  This is the evidence the ops agent should reach on its own when asked the S09 question.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
Write-ScenarioBanner -Id 'S09' -Title 'Zone resilience review' -Action 'verify' `
    -Simulates 'No fault: a resilience review of the request path (could East US 2 survive losing one availability zone?).' `
    -Expected 'sre-ops-eus2 reports each component, flags the single-zone ones, costs the fixes and says which need recreation.'
$rows = Get-ZonePosture $o
$rows | Format-Table Region, Component, Resource, Sku, Zones, SurvivesZoneLoss -AutoSize | Out-String -Width 220 | Write-Host
$gaps = @($rows | Where-Object { $_.SurvivesZoneLoss -notlike 'yes*' })
Write-Info "$($gaps.Count) of $($rows.Count) components would not survive a zone loss on their own. App Gateway v2 and its Standard public IP are zone-redundant by platform default. Opt-in fix: terraform -var zone_redundant=true (Container Apps environments; recreates them). APIM zones need Premium - see docs/scenarios/09-zone-resilience-review.md."
