#Requires -Version 7.2
<#
.SYNOPSIS
  S06 reset - rolls the primary orders-api back (removes FAULT_ERROR_RATE, restores APP_VERSION) and stops the load.
  Safe to run if the SRE Agent already rolled back.
#>
[CmdletBinding()]
param([switch]$KeepLoad, [switch]$KeepAlerts, [switch]$WhatIf)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
$app = if ($o['aca_app_name']) { $o['aca_app_name'] } else { 'orders-api' }
Write-ScenarioBanner -Id 'S06' -Title 'Bad release (East US 2)' -Action 'reset' -Simulates 'Roll back to the last good release.' -Expected 'No FAULT_* env vars; APP_VERSION back to the previous value.'

$st = Get-ScenarioState 'S06'
$target = if ($st['previousVersion']) { $st['previousVersion'] } else { Get-AcaEnvValue $o['rg_dr'] $app 'APP_VERSION' }
if ($WhatIf) { Write-Info "WhatIf: restore APP_VERSION=$target, remove FAULT_ERROR_RATE"; return }
$prevRev = Reset-AcaFaults -Outputs $o -App $app -AppVersion $target -NoWait
if (-not $KeepLoad) { Stop-VmLoad $o }
if ($prevRev) { Wait-AcaRevisionReady $o['rg_primary'] $app $prevRev | Out-Null }
if (-not $KeepAlerts) { Close-LabAlerts 'app-lab-orders-5xx' }  # alertState stays Acknowledged otherwise (see TROUBLESHOOTING)
Write-Info 'The alert condition auto-resolves ~20-30 min after the errors stop; a re-inject before that raises no new alert.'
Set-ScenarioState 'S06' @{ previousVersion = $st['previousVersion']; resetAt = (Get-Date).ToUniversalTime().ToString('o') }
