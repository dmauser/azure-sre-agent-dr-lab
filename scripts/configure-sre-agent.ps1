#Requires -Version 7.2
<#
.SYNOPSIS
  Configures the data plane of the two Azure SRE Agents of the regional failover lab.

.DESCRIPTION
  Reads the Terraform outputs (infra\terraform\outputs.tf) and applies the markdown in sre-agent\ to:

    sre-dr-cus   (DR orchestrator, Central US)
      common prompts  dr-lab-context, safety-rules
      subagents       regional-failover, dr-readiness, dr-status (read-only A2A handler)
      skills          apim-regional-failover, api-probe-analysis, frontdoor-origin-health
      knowledge       dr-runbook.md, architecture-overview.md
      scheduled task  dr-readiness-daily (13:00 UTC)
      incident plan   dr-lab-regional (alerts titled dr-lab-*, Sev1/Sev2 -> regional-failover); default plan deleted
      HTTP trigger    major-incident-p1 (best effort; portal steps printed on failure)

    sre-ops-eus2 (application agent, East US 2)
      common prompts  dr-lab-context, safety-rules
      subagents       app-incident-investigator
      skills          api-probe-analysis
      knowledge       architecture-overview.md
      incident plans  none (no Azure Monitor platform; production incidents come from ServiceNow) - default plan deleted

  {{output_name}} placeholders in the markdown are replaced with Terraform output values.
  Everything is idempotent: re-running updates the objects in place.
  A2A connections, VNet integration and the monthly agent-unit limit are portal steps; the script prints them
  (with the exact principal ids) at the end.

.PARAMETER Agent
  ops | dr | both (default).

.PARAMETER SkipIfMissing
  Exit quietly when the agents were not deployed (deploy_sre_agents = false) instead of failing.

.PARAMETER EnableA2ATool
  Adds the RemoteAgent tool to regional-failover and app-incident-investigator. Use only after the A2A
  connections exist in the portal (docs/AZURE-SRE-AGENT-SETUP.md), otherwise the subagent update is rejected.

.PARAMETER ForceKnowledge
  Re-uploads knowledge files that already exist.

.PARAMETER ResponsePlanMode
  Agent mode of the DR incident response plan (default Review).

.EXAMPLE
  ./scripts/configure-sre-agent.ps1
  ./scripts/configure-sre-agent.ps1 -Agent dr -EnableA2ATool
#>
[CmdletBinding()]
param(
    [ValidateSet('ops', 'dr', 'both')][string]$Agent = 'both',
    [string]$SubscriptionId,
    [switch]$SkipIfMissing,
    [switch]$EnableA2ATool,
    [switch]$ForceKnowledge,
    [ValidateSet('Review', 'Autonomous', 'ReadOnly')][string]$ResponsePlanMode = 'Review'
)

. "$PSScriptRoot\lib\common.ps1"

$configDir = Join-Path $script:RepoRoot 'sre-agent'
$ext = '/api/v2/extendedAgent'

# --------------------------------------------------------------- inputs ------

Write-Step 'Reading Terraform outputs'
$o = Get-TfOutputs -Refresh
if ($SubscriptionId) { Set-LabSubscription $SubscriptionId } else { $SubscriptionId = Get-LabSubscriptionId }

$agents = [ordered]@{}
if ($Agent -in 'dr', 'both') {
    $agents['dr'] = @{ name = "$($o['sre_dr_agent_name'])"; endpoint = "$($o['sre_dr_agent_endpoint'])" }
}
if ($Agent -in 'ops', 'both') {
    $agents['ops'] = @{ name = "$($o['sre_ops_agent_name'])"; endpoint = "$($o['sre_ops_agent_endpoint'])" }
}
foreach ($k in @($agents.Keys)) {
    if (-not $agents[$k].name -or -not $agents[$k].endpoint) {
        $msg = "SRE agent '$k' is not deployed (Terraform output sre_${k}_agent_name/endpoint is empty)."
        if ($SkipIfMissing) { Write-Warn2 "$msg Skipping."; $agents.Remove($k); continue }
        throw "$msg Deploy with deploy_sre_agents = true, or use -SkipIfMissing."
    }
}
if (-not $agents.Count) { Write-Warn2 'No SRE agents to configure.'; return }

# Values for {{placeholder}} substitution (non-sensitive outputs only).
$values = @{}
foreach ($k in $o.Keys) { if ($o[$k] -is [string] -or $o[$k] -is [ValueType]) { $values[$k] = "$($o[$k])" } }

function Expand-Placeholders([string]$Text) {
    return [regex]::Replace($Text, '\{\{\s*([a-zA-Z0-9_]+)\s*\}\}', {
            param($m)
            $key = $m.Groups[1].Value
            if ($values.ContainsKey($key) -and $values[$key]) { return $values[$key] }
            return $m.Value
        })
}

function Get-Spec([string]$RelativePath) {
    $spec = Read-MarkdownSpec (Join-Path $configDir $RelativePath)
    $spec.body = Expand-Placeholders $spec.body
    $spec.description = Expand-Placeholders $spec.description
    $left = [regex]::Matches($spec.body, '\{\{\s*([a-zA-Z0-9_]+)\s*\}\}') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
    if ($left) { Write-Warn2 "$RelativePath : no value for $($left -join ', ') (output empty, e.g. internet ingress not deployed)" }
    return $spec
}

# Returns the items of a list response whether it is an array, {value:[...]} or {items:[...]}.
function Get-ListItems($Response) {
    if ($null -eq $Response) { return @() }
    if ($Response -is [array]) { return $Response }
    foreach ($p in 'value', 'items', 'files') {
        if ($Response.PSObject.Properties[$p]) { return @($Response.$p) }
    }
    return @($Response)
}

function Get-ItemName($Item) {
    if ($Item -is [string]) { return $Item }
    foreach ($p in 'name', 'fileName', 'id') { if ($Item.PSObject.Properties[$p] -and $Item.$p) { return "$($Item.$p)" } }
    return ''
}

function Set-ExtendedItem([string]$Endpoint, [string]$Collection, [string]$Name, [string]$Type, [hashtable]$Properties, [int]$Retries = 2) {
    $body = @{ name = $Name; type = $Type; tags = @(); properties = $Properties }
    Invoke-SreApi -Method Put -Endpoint $Endpoint -Path "$ext/$Collection/$Name" -Body $body -Retries $Retries -RetryDelay 20 | Out-Null
}

function Get-Names([string]$Endpoint, [string]$Collection) {
    try { return @(Get-ListItems (Invoke-SreApi -Method Get -Endpoint $Endpoint -Path "$ext/$Collection") | ForEach-Object { Get-ItemName $_ } | Where-Object { $_ }) }
    catch { return @('<unavailable>') }
}

# ------------------------------------------------------------ definitions ----

$readTools = @('RunAzCliReadCommands', 'QueryLogAnalyticsByWorkspaceId', 'QueryLogAnalyticsByResourceId', 'QueryAppInsightsByAppId', 'SearchMemory', 'SearchIncidentKnowledge')
$writeTools = @('RunAzCliReadCommands', 'RunAzCliWriteCommands', 'QueryLogAnalyticsByWorkspaceId', 'QueryLogAnalyticsByResourceId', 'QueryAppInsightsByAppId', 'SearchMemory', 'SearchIncidentKnowledge', 'ManageInvestigationRecord', 'PlotAreaChartWithCorrelation')
$a2a = if ($EnableA2ATool) { @('RemoteAgent') } else { @() }

$plan = @{
    dr  = @{
        prompts   = @('dr-lab-context', 'safety-rules')
        skills    = @('apim-regional-failover', 'api-probe-analysis', 'frontdoor-origin-health')
        subagents = @(
            @{ file = 'regional-failover'; tools = $writeTools + $a2a; skills = @('apim-regional-failover', 'api-probe-analysis', 'frontdoor-origin-health') }
            @{ file = 'dr-readiness'; tools = $readTools + @('PlotAreaChartWithCorrelation'); skills = @('api-probe-analysis', 'frontdoor-origin-health') }
            @{ file = 'dr-status'; tools = $readTools; skills = @('api-probe-analysis') }
        )
        knowledge = @('dr-runbook.md', 'architecture-overview.md')
        tasks     = @('dr-readiness-daily')
        triggers  = @('major-incident-p1')
    }
    ops = @{
        prompts   = @('dr-lab-context', 'safety-rules')
        skills    = @('api-probe-analysis')
        subagents = @(
            @{ file = 'app-incident-investigator'; tools = $writeTools + $a2a; skills = @('api-probe-analysis') }
        )
        knowledge = @('architecture-overview.md')
        tasks     = @()
        triggers  = @()
    }
}

$filterDefs = Get-Content (Join-Path $configDir 'incident-filters.json') -Raw | ConvertFrom-Json -AsHashtable
$state = Get-LabState
if (-not $state['sreAgents']) { $state['sreAgents'] = @{} }

# ----------------------------------------------------------------- apply -----

foreach ($key in $agents.Keys) {
    $ag = $agents[$key]; $ep = $ag.endpoint.TrimEnd('/'); $p = $plan[$key]
    Write-Step "[$($ag.name)] $ep"

    # Fail fast with a clear message when the data plane is not reachable / not authorized.
    try { Invoke-SreApi -Method Get -Endpoint $ep -Path "$ext/commonprompts" -Retries 3 -RetryDelay 20 | Out-Null }
    catch {
        Write-Fail "Data plane not reachable: $_"
        Write-Info 'The deployer needs the SRE Agent Administrator role on the agent (Terraform assigns it; RBAC can take ~5 minutes).'
        Write-Info 'A brand-new agent can need a few minutes before its endpoint answers. Re-run this script.'
        continue
    }

    Write-Step "[$($ag.name)] Common prompts"
    foreach ($n in $p.prompts) {
        $s = Get-Spec "common-prompts\$n.md"
        Set-ExtendedItem $ep 'commonprompts' $s.name 'CommonPrompt' @{ prompt = $s.body }
        Write-Ok $s.name
    }

    Write-Step "[$($ag.name)] Skills"
    foreach ($n in $p.skills) {
        $s = Get-Spec "skills\$n.md"
        $tools = if ($s['tools']) { @($s['tools'] -split '\s*,\s*' | Where-Object { $_ }) } else { @('RunAzCliReadCommands') }
        Set-ExtendedItem $ep 'skills' $s.name 'Skill' @{
            name = $s.name; description = $s.description; tools = $tools; skillContent = $s.body; additionalFiles = @()
        }
        Write-Ok $s.name
    }

    Write-Step "[$($ag.name)] Subagents"
    foreach ($sa in $p.subagents) {
        $s = Get-Spec "subagents\$($sa.file).md"
        try {
            Set-ExtendedItem $ep 'agents' $s.name 'ExtendedAgent' @{
                instructions       = $s.body
                handoffDescription = $s.description
                handoffs           = @()
                tools              = @($sa.tools | Select-Object -Unique)
                agentType          = 'Autonomous'
                temperature        = 0.2
                enableSkills       = $true
                allowedSkills      = @($sa.skills)
            }
            Write-Ok "$($s.name) (tools: $(@($sa.tools | Select-Object -Unique).Count), skills: $($sa.skills -join ', '))"
        } catch {
            if ($EnableA2ATool) { Write-Fail "$($s.name): $_"; Write-Info 'RemoteAgent requires an Outgoing A2A connection on this agent first. Re-run without -EnableA2ATool or create the connection.' }
            else { throw }
        }
    }

    Write-Step "[$($ag.name)] Knowledge base"
    $existing = @()
    try { $existing = @(Get-ListItems (Invoke-SreApi -Method Get -Endpoint $ep -Path '/api/v1/AgentMemory/files') | ForEach-Object { Get-ItemName $_ }) }
    catch { Write-Warn2 "Could not list knowledge files: $_" }
    $client = [System.Net.Http.HttpClient]::new()
    try {
        foreach ($file in $p.knowledge) {
            if (-not $ForceKnowledge -and ($existing | Where-Object { "$_" -like "*$file" })) { Write-Ok "$file (already uploaded)"; continue }
            $text = Expand-Placeholders ((Get-Content (Join-Path $configDir "knowledge\$file") -Raw))
            $form = [System.Net.Http.MultipartFormDataContent]::new()
            $content = [System.Net.Http.ByteArrayContent]::new([Text.Encoding]::UTF8.GetBytes($text))
            $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('text/markdown')
            $form.Add($content, 'files', $file)
            $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, "$ep/api/v1/AgentMemory/upload?triggerIndexing=true")
            $req.Headers.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', (Get-SreToken))
            $req.Content = $form
            $resp = $client.SendAsync($req).GetAwaiter().GetResult()
            if ($resp.IsSuccessStatusCode) { Write-Ok "$file uploaded (indexing)" }
            else { Write-Warn2 "$file upload failed: $([int]$resp.StatusCode) $($resp.Content.ReadAsStringAsync().GetAwaiter().GetResult())" }
        }
    } finally { $client.Dispose() }

    if ($p.tasks.Count) {
        Write-Step "[$($ag.name)] Scheduled tasks"
        foreach ($n in $p.tasks) {
            $s = Get-Spec "scheduled-tasks\$n.md"
            try {
                Set-ExtendedItem $ep 'scheduledtasks' $s.name 'ScheduledTask' @{
                    name = $s.name; description = $s.description; cronExpression = $s['cronExpression']
                    agentPrompt = $s.body; agent = $s['agent']; agentMode = ($s['agentMode'] ?? 'Review'); isEnabled = $true
                }
                Write-Ok "$($s.name) ($($s['cronExpression']) UTC -> $($s['agent']))"
            } catch { Write-Warn2 "$($s.name): $_  (create it in the portal: Scheduled tasks > New, cron '$($s['cronExpression'])', subagent $($s['agent']))" }
        }
    }

    Write-Step "[$($ag.name)] Incident response plans"
    $wanted = @($filterDefs[$key] ?? @())
    foreach ($f in $wanted) {
        $props = @{
            incidentPlatform                  = 'AzMonitor'
            isEnabled                         = [bool]$f.isEnabled
            priorities                        = @($f.priorities)
            titleContains                     = $f.titleContains
            handlingAgent                     = $f.handlingAgent
            agentMode                         = if ($key -eq 'dr') { $ResponsePlanMode } else { $f.agentMode }
            maxAutomatedInvestigationAttempts = [int]($f.maxAutomatedInvestigationAttempts ?? 1)
        }
        # The incident platform finishes provisioning after the agent: retry for up to ~2.5 minutes.
        try {
            Set-ExtendedItem $ep 'incidentFilters' $f.name 'IncidentFilter' $props -Retries 5
            Write-Ok "$($f.name): '$($f.titleContains)*' $($f.priorities -join '/') -> $($f.handlingAgent) ($($props.agentMode))"
        } catch { Write-Warn2 "$($f.name): $_ (is the Azure Monitor incident platform connected? Re-run later.)" }
    }
    $keep = @($wanted | ForEach-Object { $_.name })
    try {
        foreach ($item in Get-ListItems (Invoke-SreApi -Method Get -Endpoint $ep -Path "$ext/incidentFilters")) {
            $n = Get-ItemName $item
            if ($n -and $n -notin $keep) {
                Invoke-SreApi -Method Delete -Endpoint $ep -Path "$ext/incidentFilters/$n" | Out-Null
                Write-Ok "deleted response plan '$n' (default/stale)"
            }
        }
    } catch { Write-Warn2 "Could not list/clean response plans: $_" }
    if ($key -eq 'ops') { Write-Info 'Ops agent: no Azure Monitor response plans in the lab (production: ServiceNow incident platform).' }

    foreach ($n in $p.triggers) {
        Write-Step "[$($ag.name)] HTTP trigger $n"
        $s = Get-Spec "http-triggers\$n.md"
        $triggerId = $null; $triggerUrl = $null
        try {
            $list = Get-ListItems (Invoke-SreApi -Method Get -Endpoint $ep -Path '/api/v1/httpTriggers')
            $found = $list | Where-Object { (Get-ItemName $_) -eq $s.name -or ($_.PSObject.Properties['name'] -and $_.name -eq $s.name) } | Select-Object -First 1
        } catch { $found = $null; Write-Warn2 "Could not list HTTP triggers: $_" }
        $body = @{
            name = $s.name; description = $s.description
            agentPrompt = $s.body; prompt = $s.body
            agent = $s['agent']; handlingAgent = $s['agent']; agentName = $s['agent']
            agentMode = ($s['agentMode'] ?? 'Review'); isEnabled = $true; enabled = $true
        }
        try {
            if ($found) {
                $triggerId = if ($found.PSObject.Properties['id']) { $found.id } elseif ($found.PSObject.Properties['triggerId']) { $found.triggerId } else { $null }
                if ($triggerId) { Invoke-SreApi -Method Put -Endpoint $ep -Path "/api/v1/httptriggers/$triggerId" -Body $body | Out-Null }
                $res = $found
            } else {
                $res = Invoke-SreApi -Method Post -Endpoint $ep -Path '/api/v1/httptriggers/create' -Body $body
            }
            if ($res) {
                foreach ($pn in 'id', 'triggerId') { if (-not $triggerId -and $res.PSObject.Properties[$pn]) { $triggerId = "$($res.$pn)" } }
                foreach ($pn in 'triggerUrl', 'url', 'invokeUrl') { if (-not $triggerUrl -and $res.PSObject.Properties[$pn]) { $triggerUrl = "$($res.$pn)" } }
            }
            if (-not $triggerUrl -and $triggerId) { $triggerUrl = "$ep/api/v1/httptriggers/trigger/$triggerId" }
            if ($triggerId) {
                Write-Ok "$($s.name) id $triggerId"
                Write-Info "Invoke: POST $triggerUrl (caller needs 'SRE Agent Standard User'; scenario S03 does this)"
                $state['sreAgents']['httpTrigger'] = @{ name = $s.name; id = $triggerId; url = $triggerUrl; agent = $ag.name }
            } else { throw 'no trigger id returned' }
        } catch {
            Write-Warn2 "HTTP trigger API call failed ($_). Create it in the portal:"
            Write-Info "  sre.azure.com > $($ag.name) > Builder > HTTP triggers > New"
            Write-Info "  Name: $($s.name)   Subagent: $($s['agent'])   Mode: Review"
            Write-Info "  Prompt: copy the body of sre-agent\http-triggers\$n.md (keeps the {payload.*} placeholders)"
            Write-Info "  Then save its id:  ./scripts/configure-sre-agent.ps1 -Agent dr  (re-run finds it by name)"
        }
    }

    Write-Step "[$($ag.name)] Summary"
    foreach ($c in 'commonprompts', 'skills', 'agents', 'incidentFilters', 'scheduledtasks') {
        Write-Ok ("{0,-16} {1}" -f $c, ((Get-Names $ep $c) -join ', '))
    }
    $state['sreAgents'][$key] = @{ name = $ag.name; endpoint = $ep; configuredAt = (Get-Date).ToUniversalTime().ToString('o'); a2aTool = [bool]$EnableA2ATool }
}

$fresh = Get-LabState
$fresh['sreAgents'] = $state['sreAgents']
Save-LabState $fresh

# ----------------------------------------------------------- portal steps ----

$opsSys = $o['sre_ops_system_principal_id']; $drSys = $o['sre_dr_system_principal_id']
$drVnetSubnet = "/subscriptions/$SubscriptionId/resourceGroups/$($o['rg_dr'])/providers/Microsoft.Network/virtualNetworks/$($o['dr_vnet_name'])/subnets/snet-sre-agent"

Write-Step 'Portal-only steps (https://sre.azure.com) - see docs/AZURE-SRE-AGENT-SETUP.md'
Write-Host @"
  0. Both agents: Settings > enable 'Early access to features' (required for Agent-to-Agent).

  1. A2A, ops -> DR (required for S05 and the ops agent's regional check)
     a) $($o['sre_dr_agent_name']) > Settings > Agent-to-Agent > Incoming connections > Add
          Caller principal (object) id : $opsSys   ($($o['sre_ops_agent_name']) system identity)
          Handler subagent              : dr-status
          Role                          : SRE Agent Agent-to-Agent Caller
     b) Copy the Agent Card URL shown for that connection.
     c) $($o['sre_ops_agent_name']) > Settings > Agent-to-Agent > Outgoing connections > Add
          Agent Card URL : <from b>
          Description    : DR agent in Central US. Ask (read-only) whether there is a regional event in East US 2,
                           which region serves the Orders API, and whether DR is ready.

  2. A2A, DR -> ops (optional; the DR agent asks the ops agent about application errors)
     a) $($o['sre_ops_agent_name']) > Incoming connections > Add: caller $drSys ($($o['sre_dr_agent_name']) system identity),
        handler app-incident-investigator, role SRE Agent Agent-to-Agent Caller.
     b) $($o['sre_dr_agent_name']) > Outgoing connections > Add with that Agent Card URL.

     Then: ./scripts/configure-sre-agent.ps1 -EnableA2ATool   (adds the RemoteAgent tool to the subagents)

  3. VNet integration (DR agent egress into the DR VNet; outbound only)
     $($o['sre_dr_agent_name']) > Settings > Networking > Virtual network integration
          Subnet : snet-sre-agent (10.20.5.0/27) in $($o['dr_vnet_name'])
          Id     : $drVnetSubnet

  4. Monthly active-flow (AAU) limit: each agent > Settings > Billing - 500 AAU (USD 50, the minimum) covers a lab
     (investigation ~12-35 AAU, approved failover ~30-87 AAU, daily readiness task ~10 AAU). The always-on charge
     (4 AAU/agent-hour, ~USD 292/agent/month) is billed until the agent is deleted - stopping does not stop it.

  5. Approvals: agents run in Review mode. Approve in the chat, or connect Microsoft Teams (Settings > Connectors)
     - approvers need the SRE Agent Administrator role on the agent.

  6. Remediation permissions (failover writes are opt-in): ./scripts/enable-sre-remediation.ps1
"@
Write-Ok 'SRE Agent configuration complete.'
