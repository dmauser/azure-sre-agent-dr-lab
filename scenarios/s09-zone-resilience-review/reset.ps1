#Requires -Version 7.2
<#
.SYNOPSIS
  S09 reset - nothing to undo (the scenario is read-only).
#>
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
Write-ScenarioBanner -Id 'S09' -Title 'Zone resilience review' -Action 'reset' -Simulates 'Read-only scenario.' -Expected 'Nothing to reset.'
Set-ScenarioState 'S09' @{ resetAt = (Get-Date).ToUniversalTime().ToString('o') }
Write-Ok 'Nothing to reset.'
