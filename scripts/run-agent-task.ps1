#Requires -Version 7.2
<#
.SYNOPSIS
  Runs a one-off, pre-approved change through an SRE Agent as an Autonomous scheduled task, so the agent itself
  executes the fix in a thread that no human has to approve.

.DESCRIPTION
  Chat threads (portal chat, ask-agent.ps1, REST) always run in Review mode: every az write the agent proposes
  becomes a Pending "Updating Azure resource" card that only the Execute / Approve button at https://sre.azure.com
  (or Teams) can release. A reply of "approve" or a REST call cannot. Incident, HTTP-trigger and scheduled-task
  threads take their mode from the response plan / trigger / task, so an Autonomous task is the scriptable way to
  have the agent perform a remediation that has no alert behind it (for example S04, DR configuration drift).

  The script creates a scheduled task (maxExecutions 1, Autonomous, default agent) that fires at the next minute
  boundary, waits for its thread with watch-agent-thread.ps1, then deletes the task. The default agent is used
  because the dr-readiness subagent is read-only by design.

.EXAMPLE
  ./scripts/run-agent-task.ps1 -Agent dr -Name s04-drift-resync -Prompt (Get-Content ./scenarios/s04-dr-config-drift/agent-fix.md -Raw)
#>
[CmdletBinding()]
param(
    [ValidateSet('ops', 'dr')][string]$Agent = 'dr',
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]{3,60}$')][string]$Name,
    [Parameter(Mandatory)][string]$Prompt,
    # Subagent to run the task as; empty = the default agent (has the write tools).
    [string]$Subagent,
    [int]$TimeoutMinutes = 20,
    [switch]$KeepTask
)

Set-StrictMode -Off
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\common.ps1"
Set-StrictMode -Off
$o = Get-TfOutputs
$ep = Get-RequiredOutput $o "sre_${Agent}_agent_endpoint"

function Get-Task { @(Invoke-SreApi -Method GET -Endpoint $ep -Path '/api/v1/scheduledtasks') | ForEach-Object { $_ } | Where-Object name -EQ $Name }
foreach ($old in @(Get-Task)) { Invoke-SreApi -Method DELETE -Endpoint $ep -Path "/api/v1/scheduledtasks/$($old.id)" | Out-Null }

# Cron has minute resolution: fire at least 90 s from now so the scheduler picks the task up.
$at = (Get-Date).ToUniversalTime().AddSeconds(90)
$at = $at.AddSeconds(60 - $at.Second)
$body = @{
    name = $Name; description = "One-off agent-executed change ($Name), created by run-agent-task.ps1."
    cronExpression = "$($at.Minute) $($at.Hour) * * *"; agentPrompt = $Prompt; agentMode = 'Autonomous'; maxExecutions = 1
}
if ($Subagent) { $body.agent = $Subagent }
$started = Get-Date
Invoke-SreApi -Method POST -Endpoint $ep -Path '/api/v1/scheduledtasks' -Body $body | Out-Null
$task = Get-Task
if (-not $task) { throw "Scheduled task '$Name' was not created on sre-$Agent." }
Write-Ok "Task '$Name' on sre-$Agent fires at $($at.ToString('HH:mm'))Z (Autonomous, $(if ($Subagent) { $Subagent } else { 'default agent' }))"

try {
    & "$PSScriptRoot\watch-agent-thread.ps1" -Agent $Agent -After $started -TitleMatch ([regex]::Escape("Scheduled Task: $Name")) `
        -WaitForThreadMinutes 6 -TimeoutMinutes $TimeoutMinutes
} finally {
    if (-not $KeepTask) {
        foreach ($t in @(Get-Task)) { Invoke-SreApi -Method DELETE -Endpoint $ep -Path "/api/v1/scheduledtasks/$($t.id)" | Out-Null }
        Write-Info "Task '$Name' deleted."
    }
}
