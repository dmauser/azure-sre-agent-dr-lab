#Requires -Version 7.2
<#
.SYNOPSIS
  Simulates a ServiceNow P1 / major incident by invoking the DR agent's HTTP trigger.

.DESCRIPTION
  In production an ITSM rule (e.g. ServiceNow) posts the major incident to the sre-dr-cus HTTP trigger
  'major-incident-p1'. This script sends the same payload:
    { incidentNumber, priority: "P1", shortDescription, affectedService: "Orders API", region: "eastus2" }

  Trigger id resolution: -TriggerId, then .lab-state.json (sreAgents.httpTrigger written by
  configure-sre-agent.ps1), then a lookup by name on the agent's HTTP trigger list.
  The caller needs the 'SRE Agent Standard User' role (or higher) on the agent.

.EXAMPLE
  ./scripts/simulate-major-incident.ps1
.EXAMPLE
  ./scripts/simulate-major-incident.ps1 -ShortDescription 'Orders API unavailable from branch offices'
#>
[CmdletBinding()]
param(
    [string]$TriggerId,
    [string]$TriggerName = 'major-incident-p1',
    [string]$IncidentNumber = ('INC{0:D7}' -f (Get-Random -Minimum 1000000 -Maximum 9999999)),
    [string]$ShortDescription = 'Orders API unavailable for on-premises clients - suspected East US 2 regional outage',
    [string]$Region = 'eastus2',
    # Agent endpoint override (defaults to the DR agent endpoint output).
    [string]$Endpoint
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\common.ps1"
$o = Get-TfOutputs
$state = Get-LabState

if (-not $Endpoint) { $Endpoint = $o['sre_dr_agent_endpoint'] }
if (-not $Endpoint -and $o['sre_dr_agent_id']) {
    $a = Invoke-AzRest -Method get -Url "$($o['sre_dr_agent_id'])?api-version=2026-01-01" -AllowFail
    if ($a) { $Endpoint = $a['properties']['agentEndpoint'] }
}
if (-not $Endpoint) { throw 'DR agent endpoint not found (deploy with SRE agents, or pass -Endpoint).' }

if (-not $TriggerId -and $state['sreAgents'] -and $state['sreAgents']['httpTrigger']) { $TriggerId = $state['sreAgents']['httpTrigger']['id'] }
if (-not $TriggerId) {
    Write-Info "Looking up HTTP trigger '$TriggerName' on $Endpoint"
    $list = Invoke-SreApi -Method Get -Endpoint $Endpoint -Path '/api/v1/httptriggers'
    $items = if ($list -and $list.PSObject.Properties['value']) { @($list.value) } else { @($list) }
    $hit = @($items | Where-Object { $_ -and $_.PSObject.Properties['name'] -and $_.name -eq $TriggerName }) | Select-Object -First 1
    if ($hit) { $TriggerId = if ($hit.PSObject.Properties['id']) { "$($hit.id)" } else { "$($hit.triggerId)" } }
}
if (-not $TriggerId) { throw "HTTP trigger '$TriggerName' not found. Run ./scripts/configure-sre-agent.ps1 or pass -TriggerId." }

$payload = [ordered]@{
    incidentNumber   = $IncidentNumber
    priority         = 'P1'
    shortDescription = $ShortDescription
    affectedService  = 'Orders API'
    region           = $Region
    openedAt         = (Get-Date).ToUniversalTime().ToString('o')
    source           = 'simulated-itsm'
}

Write-Step "Simulating major incident $IncidentNumber (P1) -> $Endpoint (trigger $TriggerId)"
$payload | ConvertTo-Json | Write-Host
$res = Invoke-SreApi -Method Post -Endpoint $Endpoint -Path "/api/v1/httptriggers/trigger/$TriggerId" -Body $payload
$threadId = if ($res -and $res.PSObject.Properties['threadId']) { $res.threadId } else { $null }
Write-Ok "Trigger accepted$(if ($threadId) { "; thread $threadId" })"
Write-Info 'Follow the investigation in sre.azure.com > sre-dr-cus > Incidents / Threads.'
Update-LabState @{ lastMajorIncident = @{ incidentNumber = $IncidentNumber; triggerId = $TriggerId; endpoint = $Endpoint; threadId = $threadId; sentAt = $payload.openedAt } } | Out-Null
if ($threadId) { return $threadId }
