#Requires -Version 7.2
<#
.SYNOPSIS
  S02 reset - posts a 'Resolved' SimulatedServiceHealth_CL row with the same TrackingId.
#>
[CmdletBinding()]
param([switch]$WhatIf)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
Write-ScenarioBanner -Id 'S02' -Title 'Service Health advisory (East US 2)' -Action 'reset' -Simulates 'Azure marks the incident resolved.' -Expected 'Alert resolves; agent can recommend failback.'

$st = Get-ScenarioState 'S02'
if (-not $st['trackingId'] -or $st['status'] -ne 'Active') { Write-Ok 'No active simulated Service Health incident.'; return }
if ($WhatIf) { Write-Info "WhatIf: ingest Resolved row TrackingId=$($st['trackingId'])"; return }
Send-SimulatedServiceHealth -Outputs $o -TrackingId $st['trackingId'] -Status 'Resolved' `
    -Title 'Service degradation - API Management - East US 2' -Description 'Mitigated. Engineers confirmed the issue is resolved. (SIMULATED for the Contoso DR lab)'
$st['status'] = 'Resolved'; $st['resolvedAt'] = (Get-Date).ToUniversalTime().ToString('o')
Set-ScenarioState 'S02' $st
Write-Ok "Resolved row sent for $($st['trackingId'])."
