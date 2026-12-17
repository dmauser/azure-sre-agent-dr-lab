#Requires -Version 7.2
<#
.SYNOPSIS
  S03 reset - nothing to undo (the incident is only a message to the agent).
#>
[CmdletBinding()]
param([switch]$WhatIf)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
Write-ScenarioBanner -Id 'S03' -Title 'Major incident P1 (ITSM)' -Action 'reset' -Simulates 'Incident closed.' -Expected 'No infrastructure change to revert.'
if (-not $WhatIf) { Set-ScenarioState 'S03' @{ resetAt = (Get-Date).ToUniversalTime().ToString('o') } }
Write-Ok 'S03 has no infrastructure changes to reset. Close the thread in sre.azure.com if desired; run ./scripts/failback.ps1 if a failover was executed.'
