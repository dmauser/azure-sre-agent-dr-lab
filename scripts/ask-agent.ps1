#Requires -Version 7.2
<#
.SYNOPSIS
  Starts (or continues) a chat thread with an SRE Agent from the command line and streams its activity.

.DESCRIPTION
  Uses the agent data plane (POST /api/v1/threads, POST /api/v1/threads/{id}/messages) - the same routes the
  portal chat and the Azure MCP server use. Handy for rehearsals: trigger the DR-readiness check for S04, ask
  for a GO/NO-GO verdict for S03, or ask the ops agent for primary-region health.

  The script polls the thread and prints each new tool call (az commands, with status) and the agent's final
  answer. Pending Az CLI writes are reported but never approved here - approve them in https://sre.azure.com
  or Teams (see scripts/sre-approvals.ps1).

.EXAMPLE
  ./scripts/ask-agent.ps1 -Message '/agent dr-readiness Run a full DR readiness check and give a GO/NO-GO verdict.'
  ./scripts/ask-agent.ps1 -Agent ops -Message 'Is East US 2 healthy? Check APIM, App Gateway and orders-api.'
  ./scripts/ask-agent.ps1 -ThreadId <id> -Message 'Summarise the blockers in one table.'
  ./scripts/ask-agent.ps1 -ThreadId <id> -Cancel -Message 'The A2A call hung - continue without it.'
#>
[CmdletBinding()]
param(
    [ValidateSet('dr', 'ops')][string]$Agent = 'dr',
    [Parameter(Mandatory)][string]$Message,
    [string]$ThreadId,
    [int]$TimeoutMinutes = 15,
    [int]$IntervalSeconds = 15,
    [switch]$NoWait,
    # Stop the thread's running turn (POST /api/v1/threads/{id}/cancel) before sending - e.g. a hung A2A call.
    [switch]$Cancel
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\common.ps1"

$o = Get-TfOutputs
$endpoint = Get-RequiredOutput $o "sre_${Agent}_agent_endpoint"
$user = if ($env:USERNAME) { $env:USERNAME } elseif ($env:USER) { $env:USER } else { 'lab-operator' }

function Get-Messages([string]$Id) {
    $r = Invoke-SreApi -Method GET -Endpoint $endpoint -Path "/api/v1/threads/$Id/messages" -Retries 3 -RetryDelay 10
    if ($null -eq $r) { return @() }
    $items = if ($r.PSObject.Properties['value']) { @($r.value) } else { @($r) }
    @($items | Sort-Object { [datetime]$_.timeStamp })
}

$started = (Get-Date).ToUniversalTime()
if ($Cancel) {
    if (-not $ThreadId) { throw '-Cancel needs -ThreadId.' }
    Invoke-SreApi -Method POST -Endpoint $endpoint -Path "/api/v1/threads/$ThreadId/cancel" -Body @{} | Out-Null
    Write-Ok "Cancellation requested for the running turn on thread $ThreadId."
    Start-Sleep -Seconds 15
}
if ($ThreadId) {
    try {
        Invoke-SreApi -Method POST -Endpoint $endpoint -Path "/api/v1/threads/$ThreadId/messages" `
            -Body @{ text = $Message; userId = $user; displayName = $user } | Out-Null
    } catch {
        if ("$_" -match '\(422\)') { throw "Thread $ThreadId is busy (a turn is still running). Wait, or rerun with -Cancel to stop the running turn first." }
        throw
    }
} else {
    $t = Invoke-SreApi -Method POST -Endpoint $endpoint -Path '/api/v1/threads' `
        -Body @{ startMessage = @{ text = $Message; userId = $user; displayName = $user; agent = '' } }
    $ThreadId = if ($t -and $t.PSObject.Properties['id']) { $t.id } elseif ($t -and $t.PSObject.Properties['threadId']) { $t.threadId } else { throw 'Thread create returned no id.' }
}
Write-Step "SRE Agent $Agent - thread $ThreadId"
Write-Info "Portal: https://sre.azure.com (agent sre-$(if ($Agent -eq 'dr') {'dr-cus'} else {'ops-eus2'}), thread $ThreadId)"
if ($NoWait) { return }

$seen = @{}
$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
$lastText = $null
$quietPolls = 0
do {
    Start-Sleep -Seconds $IntervalSeconds
    $msgs = Get-Messages $ThreadId | Where-Object { [datetime]$_.timeStamp -ge $started.AddSeconds(-5) }
    $busy = $false
    foreach ($m in $msgs) {
        $cli = if ($m.PSObject.Properties['azCliExecution']) { $m.azCliExecution } else { $null }
        $key = "$($m.id)|$(if ($cli) { $cli.status })"
        if ($cli) {
            if ($cli.status -in 'Running', 'Queued') { $busy = $true }
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            $cmd = "$($cli.command)"; if ($cmd.Length -gt 150) { $cmd = $cmd.Substring(0, 150) + '...' }
            switch ($cli.status) {
                'Completed' { Write-Ok "az  $cmd" }
                'Failed' { Write-Warn2 "az FAILED  $cmd  :: $("$($cli.error)".Split("`n")[0])" }
                'Pending' { Write-Warn2 "az PENDING APPROVAL (portal/Teams)  $cmd" }
                default { }
            }
        } elseif ("$($m.author.role)" -ne 'User' -and $m.PSObject.Properties['isComplete'] -and -not $m.isComplete) {
            $busy = $true
        }
    }
    $last = $msgs | Where-Object { "$($_.author.role)" -ne 'User' -and $_.text } | Select-Object -Last 1
    if ($last -and $last.text -ne $lastText) { $lastText = $last.text; $quietPolls = 0 } else { $quietPolls++ }
    # Treat the thread as finished after 3 quiet polls with no running tool call and a substantial last answer.
    $done = (-not $busy) -and $quietPolls -ge 3 -and $lastText -and $lastText.Length -gt 200
} while (-not $done -and (Get-Date) -lt $deadline)

Write-Host ''
Write-Step 'Agent answer'
Write-Host $lastText
