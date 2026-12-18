#Requires -Version 7.2
<#
.SYNOPSIS
  S07 reset - removes FAULT_LATENCY_MS from the primary orders-api and stops the load.
#>
[CmdletBinding()]
param([switch]$KeepLoad, [switch]$KeepAlerts, [switch]$WhatIf)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
$app = if ($o['aca_app_name']) { $o['aca_app_name'] } else { 'orders-api' }
Write-ScenarioBanner -Id 'S07' -Title 'Latency degradation (East US 2)' -Action 'reset' -Simulates 'Remove the slow dependency.' -Expected 'No FAULT_* env vars on the primary orders-api.'
if ($WhatIf) { Write-Info 'WhatIf: remove FAULT_LATENCY_MS'; return }
$prevRev = Reset-AcaFaults -Outputs $o -App $app -NoWait
if (-not $KeepLoad) { Stop-VmLoad $o }
if ($prevRev) { Wait-AcaRevisionReady $o['rg_primary'] $app $prevRev | Out-Null }
if (-not $KeepAlerts) { Close-LabAlerts 'app-lab-orders-latency-eus2' }  # alertState stays Acknowledged otherwise (see TROUBLESHOOTING)
Write-Info 'The alert condition auto-resolves ~20-30 min after latency recovers; a re-inject before that raises no new alert.'
Set-ScenarioState 'S07' @{ resetAt = (Get-Date).ToUniversalTime().ToString('o') }
