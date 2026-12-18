#Requires -Version 7.2
<#
.SYNOPSIS
  S06 verify - shows the bad release, the 5xx mix in the East US 2 gateway logs, app-lab-* alerts, and
  proves the DR side stayed quiet (no dr-lab-* alerts, probes green).
#>
[CmdletBinding()]
param([int]$Minutes = 15, [switch]$CheckLoad)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
Show-InRegionStatus -Outputs $o -Id 'S06' -Title 'Bad release (East US 2)' -Minutes $Minutes -EnvNames @('APP_VERSION', 'FAULT_ERROR_RATE') -AlertPrefix 'app-lab-orders-5xx-eus2' -CheckLoad:$CheckLoad
