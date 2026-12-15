#Requires -Version 7.2
<#
.SYNOPSIS
  S09 "inject" - nothing is broken. Prints (and with -Send, sends) the review question to the ops agent.
#>
[CmdletBinding()]
param([switch]$Send)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
Write-ScenarioBanner -Id 'S09' -Title 'Zone resilience review' -Action 'inject' `
    -Simulates 'No fault. A platform owner asks the ops agent for a zone-resilience review.' `
    -Expected 'sre-ops-eus2 inventories the path with Azure CLI / Resource Graph and answers per component; no change is made without approval.'
$prompt = 'Review the zone resilience of the primary region (East US 2) for the orders API path: Application Gateway, its public IP, the Container Apps environment, API Management and the on-prem probe VM. For each, tell me whether it survives the loss of one availability zone, what it would cost to fix, and whether any fix needs recreation. Do not change anything.'
Set-ScenarioState 'S09' @{ prompt = $prompt; injectedAt = (Get-Date).ToUniversalTime().ToString('o') }
Write-Step 'Ask sre-ops-eus2 (portal chat, Teams, or -Send):'
Write-Host "  $prompt"
if ($Send) { & (Join-Path $PSScriptRoot '..\..\scripts\ask-agent.ps1') -Agent ops -Message $prompt }
