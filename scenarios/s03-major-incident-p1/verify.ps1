#Requires -Version 7.2
<#
.SYNOPSIS
  S03 verify - lists the HTTP trigger executions on the DR agent.
#>
[CmdletBinding()]
param([string]$TriggerId)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
Write-ScenarioBanner -Id 'S03' -Title 'Major incident P1 (ITSM)' -Action 'verify' -Simulates 'P1 posted to the HTTP trigger.' -Expected 'An execution with a thread id exists for the trigger.'

$state = Get-LabState
$endpoint = $o['sre_dr_agent_endpoint']
if (-not $endpoint -and $state['lastMajorIncident']) { $endpoint = $state['lastMajorIncident']['endpoint'] }
if (-not $endpoint) { throw 'DR agent endpoint unknown (agents not deployed?).' }
if (-not $TriggerId -and $state['lastMajorIncident']) { $TriggerId = $state['lastMajorIncident']['triggerId'] }
if (-not $TriggerId -and $state['sreAgents'] -and $state['sreAgents']['httpTrigger']) { $TriggerId = $state['sreAgents']['httpTrigger']['id'] }
if (-not $TriggerId) { throw 'Trigger id unknown; run inject.ps1 first or pass -TriggerId.' }

$r = Invoke-SreApi -Method Get -Endpoint $endpoint -Path "/api/v1/httptriggers/$TriggerId/executions"
$items = if ($r -and $r.PSObject.Properties['value']) { @($r.value) } else { @($r) }
$items = @($items | Where-Object { $_ })
if ($items.Count) {
    $items | Select-Object -First 10 | Format-Table -AutoSize | Out-String -Width 220 | Write-Host
    Write-Ok "$($items.Count) execution(s) for trigger $TriggerId"
} else { Write-Warn2 "No executions found for trigger $TriggerId yet." }
$st = Get-ScenarioState 'S03'
if ($st['threadId']) { Write-Info "Thread from inject: $($st['threadId']) - open it in sre.azure.com > sre-dr-cus." }
