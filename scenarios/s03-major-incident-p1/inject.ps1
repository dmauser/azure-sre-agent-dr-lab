#Requires -Version 7.2
<#
.SYNOPSIS
  S03 inject - a P1 / major incident arrives from ITSM (simulated ServiceNow) at the DR agent's HTTP trigger.
#>
[CmdletBinding()]
param([string]$TriggerId, [switch]$WhatIf)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
Write-ScenarioBanner -Id 'S03' -Title 'Major incident P1 (ITSM)' -Action 'inject' `
    -Simulates 'The service desk declares a P1 major incident: Orders API unavailable for on-premises clients in East US 2.' `
    -Expected 'sre-dr-cus starts a thread from the HTTP trigger, checks primary vs DR health (probes, api-eus2 / api-cus, Front Door), posts a status update and a go/no-go failover recommendation with the runbook steps.'

$sim = Join-Path $PSScriptRoot '..\..\scripts\simulate-major-incident.ps1'
if ($WhatIf) { Write-Info "WhatIf: $sim $(if ($TriggerId) { "-TriggerId $TriggerId" })"; return }
$args2 = @{}
if ($TriggerId) { $args2.TriggerId = $TriggerId }
$threadId = & $sim @args2
Set-ScenarioState 'S03' @{ threadId = $threadId; injectedAt = (Get-Date).ToUniversalTime().ToString('o') }
Write-Ok 'S03 injected. Run verify.ps1 to list trigger executions.'
