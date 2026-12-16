#Requires -Version 7.2
<#
.SYNOPSIS
  Lists - and optionally approves - pending Review-mode actions on an SRE Agent incident thread.

.DESCRIPTION
  The agents run in Review mode: every Azure write waits for an Administrator to approve it in the portal
  (https://sre.azure.com) or Teams 1:1. This script shows what an incident thread is waiting on.

  Two kinds of pending action exist:
    * Az CLI writes (RunAzCliWriteCommands) - the message carries azCliExecution.status = 'Pending' and NO
      approval object. Tested: the data plane exposes no REST route to approve these (every candidate id on
      POST /api/v1/approvals/{id}/approve returns 405). They are listed and must be approved in the portal or
      Teams - or, for an unattended rehearsal, run the break-glass scripts (failover.ps1 / failback.ps1).
    * Approval objects (message.approval.status = Pending | PendingAuthorization). With the 'ask' tool access
      policy, a Review-mode Az CLI write raises one (approval.promotionPattern RunAzCliWriteCommands(...),
      oboTokenScope = ARM): the portal grants it with the approver's own on-behalf-of token. Tested 2026-12:
      POST /api/v1/approvals/{id}/approve (the Azure MCP server route) also returns 405 for these, so -Approve
      only succeeds on service versions that still accept it; otherwise approve in the portal or Teams.

  For an agent-executed fix without a portal click, switch the response plan to Autonomous instead:
  ./scripts/configure-sre-agent.ps1 -Agent ops -SkipA2A -ResponsePlanMode Autonomous -ReinvestigationCooldownHours 0
  (the agent runs its proposed command once "approve" is typed in the thread), then re-run without those switches.

  Use -Watch to keep polling for a period.

.EXAMPLE
  ./scripts/sre-approvals.ps1                          # list pending actions on the newest DR incident thread
  ./scripts/sre-approvals.ps1 -Approve                 # approve pending runbook steps once
  ./scripts/sre-approvals.ps1 -Approve -Watch -Minutes 45   # keep approving runbook steps for 45 min
  ./scripts/sre-approvals.ps1 -Agent ops -ThreadId <id>
#>
[CmdletBinding()]
param(
    [ValidateSet('dr', 'ops')][string]$Agent = 'dr',
    [string]$ThreadId,
    [switch]$Approve,
    [switch]$Watch,
    [int]$Minutes = 30,
    [int]$IntervalSeconds = 20,
    # Runbook steps that may be approved unattended (failover, failback and smoke test only).
    [string[]]$AllowPattern = @(
        '^az containerapp (update|revision restart)\b.*-n orders-api\b',
        '^az network private-dns record-set a (update|show)\b.*-n api\b',
        '^az afd origin update\b.*--origin-group-name og-apim\b',
        '^az vm run-command invoke\b.*-n vm-drlab-onprem\b'
    ),
    [string[]]$DenyPattern = @('\bpeering\b', '\bnsg\b', '\brole assignment\b', '\bdelete\b', '\bkeyvault\b', '\bapim? (update|delete)\b', '\bsku\b')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\common.ps1"

$o = Get-TfOutputs
$endpoint = Get-RequiredOutput $o "sre_${Agent}_agent_endpoint"
$user = if ($env:USERNAME) { $env:USERNAME } elseif ($env:USER) { $env:USER } else { 'lab-operator' }

function Get-Items($Response) { if ($null -eq $Response) { @() } elseif ($Response.PSObject.Properties['value']) { @($Response.value) } else { @($Response) } }

function Get-TargetThread {
    if ($ThreadId) { return $ThreadId }
    $threads = Get-Items (Invoke-SreApi -Method GET -Endpoint $endpoint -Path '/api/v1/threads') |
        Where-Object { $_.title -match '^\[' } | Sort-Object { [datetime]$_.createdTimestamp } -Descending
    if (-not $threads) { throw "No incident threads on $Agent agent." }
    return $threads[0].id
}

# Returns pending actions: @{ Id; Command; Title; Kind = 'approval' | 'cli' }
function Get-PendingApprovals([string]$Thread) {
    $msgs = Get-Items (Invoke-SreApi -Method GET -Endpoint $endpoint -Path "/api/v1/threads/$Thread/messages")
    foreach ($m in $msgs) {
        $ap = if ($m.PSObject.Properties['approval']) { $m.approval } else { $null }
        $cli = if ($m.PSObject.Properties['azCliExecution']) { $m.azCliExecution } else { $null }
        if (-not $ap -and $cli -and "$($cli.status)" -eq 'Pending') {
            [pscustomobject]@{ Id = "cli:$($cli.id)"; Command = "$($cli.command)".Trim(); Title = 'Az CLI write'; Kind = 'cli' }
            continue
        }
        if (-not $ap -or -not $ap.id -or "$($ap.status)" -notmatch '^(Pending|PendingAuthorization)$') { continue }
        $cmd = ''
        foreach ($p in 'azCliExecution', 'kubectlExecution', 'mcpToolExecution') {
            if ($m.PSObject.Properties[$p] -and $m.$p -and $m.$p.PSObject.Properties['command']) { $cmd = "$($m.$p.command)"; break }
        }
        if (-not $cmd) { $cmd = "$($ap.title) $($ap.description)" }
        [pscustomobject]@{ Id = $ap.id; Command = $cmd.Trim(); Title = "$($ap.title)"; Kind = 'approval' }
    }
}

function Test-Allowed([string]$Command) {
    foreach ($d in $DenyPattern) { if ($Command -match $d) { return $false } }
    foreach ($a in $AllowPattern) { if ($Command -match $a) { return $true } }
    return $false
}

$thread = Get-TargetThread
Write-Step "SRE Agent $Agent - thread $thread"
$deadline = (Get-Date).AddMinutes($Minutes)
$approved = @{}
do {
    $pending = @(Get-PendingApprovals $thread | Where-Object { -not $approved.ContainsKey($_.Id) })
    foreach ($p in $pending) {
        $ok = Test-Allowed $p.Command
        if ($p.Kind -eq 'cli') {
            $approved[$p.Id] = $true   # report once
            $hint = if ($ok) { 'runbook step' } else { 'NOT on allow-list - review carefully' }
            Write-Warn2 "PENDING Az CLI write ($hint) - approve in https://sre.azure.com or Teams (no REST approval):  $($p.Command)"
        } elseif ($Approve -and $ok) {
            try {
                Invoke-SreApi -Method POST -Endpoint $endpoint -Path "/api/v1/approvals/$($p.Id)/approve" -Body @{ user = $user } | Out-Null
                Write-Ok "APPROVED  $($p.Command)"
            } catch { Write-Warn2 "Approve failed ($($_.Exception.Message)) - approve in the portal:  $($p.Command)" }
            $approved[$p.Id] = $true
        } elseif ($ok) {
            Write-Info "PENDING (runbook step; rerun with -Approve)  $($p.Command)"
        } else {
            $approved[$p.Id] = $true   # report once
            Write-Warn2 "PENDING (not on allow-list - approve in the portal)  $($p.Command)"
        }
    }
    if (-not $Watch) { if (-not $pending) { Write-Info 'No pending approvals.' }; break }
    Start-Sleep -Seconds $IntervalSeconds
} while ((Get-Date) -lt $deadline)
