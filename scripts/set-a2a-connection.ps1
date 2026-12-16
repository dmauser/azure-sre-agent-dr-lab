#Requires -Version 7.2
<#
.SYNOPSIS
  Enables or disables one Agent-to-Agent link between the lab SRE agents (S05 "ops agent unavailable").

.DESCRIPTION
  Flips 'enabled' on the receiver's incoming connection for the caller's user-assigned identity
  (data plane PUT /api/v2/a2a/incoming-connections/{tenantId}_{objectId}, If-Match etag). Nothing is deleted:
  the caller keeps its outgoing connection and its RemoteAgent tool, so a call simply gets refused - the same
  thing the caller sees when the other agent's region is lost.

    -Link drToOps   sre-dr-cus -> sre-ops-eus2   (S05: the DR agent cannot reach the ops agent)
    -Link opsToDr   sre-ops-eus2 -> sre-dr-cus

  configure-sre-agent.ps1 -Agent both (without -SkipA2A) re-creates both links enabled.

.EXAMPLE
  ./scripts/set-a2a-connection.ps1 -Link drToOps -State Disabled
.EXAMPLE
  ./scripts/set-a2a-connection.ps1 -Link drToOps -State Enabled
.EXAMPLE
  ./scripts/set-a2a-connection.ps1 -Show
#>
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Set')]
param(
    [Parameter(ParameterSetName = 'Set')][ValidateSet('drToOps', 'opsToDr')][string]$Link = 'drToOps',
    [Parameter(ParameterSetName = 'Set', Mandatory)][ValidateSet('Enabled', 'Disabled')][string]$State,
    [Parameter(ParameterSetName = 'Show')][switch]$Show
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\common.ps1"
$o = Get-TfOutputs

function Invoke-A2A([string]$Method, [string]$Endpoint, [string]$Path, $Body, [hashtable]$Headers = @{}) {
    $req = @{ Uri = "$($Endpoint.TrimEnd('/'))/api/v2/a2a/$Path"; Method = $Method; TimeoutSec = 90; UseBasicParsing = $true
              Headers = @{ Authorization = "Bearer $(Get-SreToken)" } + $Headers }
    if ($null -ne $Body) { $req.Body = ($Body | ConvertTo-Json -Depth 10 -Compress); $req.ContentType = 'application/json' }
    $r = Invoke-WebRequest @req
    if ($r.Content) { return $r.Content | ConvertFrom-Json }
}

$links = @{ drToOps = @{ caller = 'dr'; receiver = 'ops' }; opsToDr = @{ caller = 'ops'; receiver = 'dr' } }
$tenantId = "$($o['tenant_id'])".ToLower()

function Get-Incoming([string]$Name) {
    $l = $links[$Name]
    $ep = "$($o["sre_$($l.receiver)_agent_endpoint"])"
    $oid = "$($o["sre_$($l.caller)_principal_id"])".ToLower()
    if (-not $ep -or -not $oid) { throw "SRE agents are not deployed (Terraform outputs sre_*_agent_endpoint / sre_*_principal_id are empty)." }
    $cur = @((Invoke-A2A Get $ep 'incoming-connections').value) | Where-Object { $_.callerKey -eq "${tenantId}_$oid" } | Select-Object -First 1
    return @{ ep = $ep; key = "${tenantId}_$oid"; cur = $cur; caller = $o["sre_$($l.caller)_agent_name"]; receiver = $o["sre_$($l.receiver)_agent_name"] }
}

if ($Show) {
    foreach ($n in $links.Keys | Sort-Object) {
        $i = Get-Incoming $n
        $s = if (-not $i.cur) { 'missing (run configure-sre-agent.ps1)' } elseif ($i.cur.enabled) { 'Enabled' } else { 'Disabled' }
        Write-Info "$n  $($i.caller) -> $($i.receiver): $s"
    }
    return
}

$i = Get-Incoming $Link
if (-not $i.cur) { throw "$($i.receiver) has no incoming connection for $($i.caller). Run ./scripts/configure-sre-agent.ps1 -Agent both first." }
$want = $State -eq 'Enabled'
if ([bool]$i.cur.enabled -eq $want) { Write-Ok "A2A $($i.caller) -> $($i.receiver) already $State"; return }
if ($PSCmdlet.ShouldProcess("$($i.caller) -> $($i.receiver)", "Set A2A incoming connection $State")) {
    $body = @{ caller = $i.cur.caller; handler = $i.cur.handler; callerDisplayName = $i.cur.callerDisplayName; enabled = $want }
    Invoke-A2A Put $i.ep "incoming-connections/$($i.key)" $body @{ 'If-Match' = $i.cur.etag } | Out-Null
    $after = (Get-Incoming $Link).cur
    if ([bool]$after.enabled -ne $want) { throw "A2A $($i.caller) -> $($i.receiver): PUT accepted but enabled is still $($after.enabled)" }
    Write-Ok "A2A $($i.caller) -> $($i.receiver): $State (handler $($i.cur.handler))"
    Update-LabState @{ a2aLinkState = @{ $Link = $State; changedAt = (Get-Date).ToUniversalTime().ToString('o') } } | Out-Null
}
