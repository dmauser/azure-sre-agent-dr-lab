#Requires -Version 7.2
<#
.SYNOPSIS
  S07 verify - p95 per operation from the East US 2 gateway logs, app-lab-* alerts, DR side quiet.
#>
[CmdletBinding()]
param([int]$Minutes = 15, [switch]$CheckLoad)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
Show-InRegionStatus -Outputs $o -Id 'S07' -Title 'Latency degradation (East US 2)' -Minutes $Minutes -EnvNames @('APP_VERSION', 'FAULT_LATENCY_MS') -AlertPrefix 'app-lab-orders-latency-eus2' -CheckLoad:$CheckLoad
