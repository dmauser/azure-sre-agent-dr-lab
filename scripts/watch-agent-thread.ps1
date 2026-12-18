#Requires -Version 7.2
<#
.SYNOPSIS
  Waits for an SRE Agent thread (incident, HTTP trigger, scheduled task or chat), follows it to completion and,
  with -AutoApprove, replies "approve" whenever the agent pauses for confirmation of a proposed fix.

.DESCRIPTION
  Used for agent-executed remediation rehearsals: put the response plan in Autonomous mode
  (configure-sre-agent.ps1 -ResponsePlanMode Autonomous -ReinvestigationCooldownHours 0), inject a scenario, then run
  this script. The agent investigates, proposes the fix and waits; this script plays the on-call engineer and sends
  the approval as a chat reply, so the agent runs the az write itself. Every az command the agent runs is printed.

  The thread is found by -ThreadId, or as the newest thread created after -After whose title matches -TitleMatch.

.EXAMPLE
  ./scripts/watch-agent-thread.ps1 -Agent ops -TitleMatch 'app-lab-orders-latency' -After (Get-Date).AddMinutes(-5) -AutoApprove
.EXAMPLE
  ./scripts/watch-agent-thread.ps1 -Agent dr -ThreadId 6e8c4741-... -AutoApprove -MaxApprovals 6
#>
[CmdletBinding()]
param(
    [ValidateSet('ops', 'dr')][string]$Agent = 'ops',
    [string]$ThreadId,
    [string]$TitleMatch = '.',
    [datetime]$After = (Get-Date).AddMinutes(-15),
    [switch]$AutoApprove,
    [string]$ApproveText = 'approve - proceed with the proposed remediation, then verify recovery and report.',
    [int]$MaxApprovals = 4,
    [int]$WaitForThreadMinutes = 30,
    [int]$TimeoutMinutes = 60,
    [int]$PollSeconds = 30
)

Set-StrictMode -Off
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\common.ps1"
Set-StrictMode -Off
$o = Get-TfOutputs
$ep = $o["sre_${Agent}_agent_endpoint"]
$user = 'lab-oncall'
$afterUtc = $After.ToUniversalTime()

if (-not $ThreadId) {
    Write-Step "Waiting up to $WaitForThreadMinutes min for a '$TitleMatch' thread on sre-$Agent created after $($afterUtc.ToString('HH:mm:ss'))Z"
    $deadline = (Get-Date).AddMinutes($WaitForThreadMinutes)
    while (-not $ThreadId) {
        # The threads API returns oldest-first, so a small top hides new threads once an agent has more.
        $r = Invoke-SreApi -Method GET -Endpoint $ep -Path '/api/v1/threads?top=1000'
        $hit = @($r.value) | Where-Object { ([datetimeoffset]$_.createdTimestamp).UtcDateTime -gt $afterUtc -and $_.title -match $TitleMatch } |
            Sort-Object { [datetimeoffset]$_.createdTimestamp } | Select-Object -First 1
        if ($hit) { $ThreadId = $hit.id; break }
        if ((Get-Date) -gt $deadline) { throw "No matching thread within $WaitForThreadMinutes min." }
        Start-Sleep -Seconds $PollSeconds
    }
}

$t0 = Get-Date
$thread = Invoke-SreApi -Method GET -Endpoint $ep -Path "/api/v1/threads/$ThreadId"
Write-Ok "Thread $ThreadId '$($thread.title)' mode=$($thread.agentMode) created $($thread.createdTimestamp)"
$seen = @{}; $approvals = 0; $approvedMsg = $null; $azCmds = [System.Collections.Generic.List[object]]::new(); $doneSince = $null
$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
while ((Get-Date) -lt $deadline) {
    $thread = Invoke-SreApi -Method GET -Endpoint $ep -Path "/api/v1/threads/$ThreadId"
    $msgs = @((Invoke-SreApi -Method GET -Endpoint $ep -Path "/api/v1/threads/$ThreadId/messages").value) | Sort-Object { [datetimeoffset]$_.timeStamp }
    foreach ($m in $msgs) {
        if ($seen.ContainsKey($m.id) -or -not $m.isComplete) { continue }
        $seen[$m.id] = $true
        $ts = ([datetimeoffset]$m.timeStamp).UtcDateTime.ToString('HH:mm:ss')
        if ($m.azCliExecution) {
            $azCmds.Add([pscustomobject]@{ time = $ts; status = $m.azCliExecution.status; command = $m.azCliExecution.command })
            Write-Info "$ts az [$($m.azCliExecution.status)] $($m.azCliExecution.command)"
        } elseif ($m.text -and $m.author.role -ne 'SREAgent') {
            Write-Info "$ts <$($m.author.displayName)> $(("$($m.text)" -replace '\s+', ' ').Substring(0, [Math]::Min(140, "$($m.text)".Length)))"
        } elseif ($m.text -and $m.messageType -ne 'TrajectoryInsight') {
            $line = ("$($m.text)" -replace '\s+', ' ')
            Write-Info "$ts agent: $($line.Substring(0, [Math]::Min(220, $line.Length)))"
        }
    }
    $status = $thread.incidentDetails.investigationStatus
    $last = $msgs | Where-Object { $_.messageType -ne 'TrajectoryInsight' } | Select-Object -Last 1
    # Tool-result messages (az, file reads, terminal) mean the agent is mid-turn; only a prose reply ends a turn.
    $isTool = $last -and ($last.azCliExecution -or $last.approval -or $last.readFileResult -or $last.fileWriteResult -or $last.terminalResult -or $last.pythonExecutionResult -or $last.taskToolExecutionGroup -or $last.mcpToolExecution -or "$($last.text)" -match '^(Read file|Edited file|Created file|Multi-edit|Terminal:|Parallel subagent)')
    $turnDone = $last -and $last.author.role -eq 'SREAgent' -and $last.isComplete -and -not $isTool -and $status -ne 'InProgress'
    # The agent ends its turn with a question when it wants a human decision (Autonomous plans still ask for in-place writes).
    $asks = $turnDone -and ("$($last.text)" -match '(?i)reply\W+approve|\bapprove\b.*\?|may i\b|shall i\b|should i\b|do you want me to|^question:|awaiting (your )?approval|needs your approval')
    if ($asks -and $last.id -ne $approvedMsg -and $AutoApprove -and $approvals -lt $MaxApprovals) {
        try {
            Invoke-SreApi -Method POST -Endpoint $ep -Path "/api/v1/threads/$ThreadId/messages" -Body @{ text = $ApproveText; userId = $user; displayName = $user } | Out-Null
            $approvals++; $approvedMsg = $last.id; $doneSince = $null
            Write-Ok "$((Get-Date).ToUniversalTime().ToString('HH:mm:ss')) sent approval #$approvals"
        } catch { if ("$_" -notmatch '\(422\)') { throw } }
    } elseif ($turnDone) {
        if (-not $doneSince) { $doneSince = Get-Date }
        elseif (((Get-Date) - $doneSince).TotalSeconds -ge 2 * $PollSeconds) { break }
    } else { $doneSince = $null }
    Start-Sleep -Seconds $PollSeconds
}

$writes = @($azCmds | Where-Object { $_.command -match '^az\s+(\S+\s+){1,4}(update|create|delete|set|remove|add|scale|start|stop|restart|purge|swap|apply|failover)\b' -or $_.command -match '^az\s+rest\b.*--method\s+(put|patch|post|delete)\b' })
[pscustomobject]@{
    threadId            = $ThreadId
    title               = $thread.title
    agentMode           = $thread.agentMode
    investigationStatus = $thread.incidentDetails.investigationStatus
    incidentStatus      = $thread.status.incidentStatus.status
    approvalsSent       = $approvals
    azCommands          = $azCmds.Count
    azWrites            = $writes
    watchedMinutes      = [Math]::Round(((Get-Date) - $t0).TotalMinutes, 1)
}
