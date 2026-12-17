#Requires -Version 7.2
<#
.SYNOPSIS
  Configures the data plane of the two Azure SRE Agents of the regional failover lab.

.DESCRIPTION
  Reads the Terraform outputs (infra\terraform\outputs.tf) and applies the markdown in sre-agent\ to:

    sre-dr-cus   (DR orchestrator, Central US)
      common prompts  dr-lab-context, safety-rules
      subagents       regional-failover, dr-readiness, dr-status (read-only A2A handler),
                      app-incident-investigator-cus (Central US in-region incidents)
      skills          apim-regional-failover, api-probe-analysis, frontdoor-origin-health
      knowledge       dr-runbook.md, architecture-overview.md
      scheduled task  dr-readiness-daily (13:00 UTC) only with -EnableReadinessSchedule; otherwise it is deleted
      incident plans  dr-lab-regional (alerts titled dr-lab-*, Sev1/Sev2 -> regional-failover)
                      app-lab-orders-*-cus (Central US in-region alerts, Sev2/Sev3 -> app-incident-investigator-cus)
                      default plan deleted
      HTTP trigger    major-incident-p1 (best effort; portal steps printed on failure)

    sre-ops-eus2 (application agent, East US 2)
      common prompts  dr-lab-context, safety-rules
      subagents       app-incident-investigator, ops-status (read-only A2A handler)
      skills          api-probe-analysis
      knowledge       architecture-overview.md
      incident plans  app-lab-orders-*-eus2 and app-lab-client (East US 2 in-region + identity alerts, Sev2/Sev3 ->
                      app-incident-investigator); default plan deleted

  incident-filters.json entries with "titleContainsAny" expand into one plan per token (plan name = token).
  {{output_name}} placeholders in the markdown are replaced with Terraform output values.
  Everything is idempotent: re-running updates the objects in place.

  Agent-to-Agent (with -Agent both): creates the incoming connection on each receiver (caller = the other agent's
  user-assigned identity, read-only handler dr-status / ops-status) and the outgoing connection on each caller
  (Agent Card URL, connect as its UAMI) through the data-plane API /api/v2/a2a/*, runs the connection check, and adds
  the RemoteAgent tool to regional-failover / app-incident-investigator when the check passes.
  VNet integration and the monthly agent-unit limit remain portal steps; the script prints them at the end.

.PARAMETER Agent
  ops | dr | both (default). A2A connections are only (re)created with 'both'.

.PARAMETER SkipIfMissing
  Exit quietly when the agents were not deployed (deploy_sre_agents = false) instead of failing.

.PARAMETER EnableA2ATool
  Forces the RemoteAgent tool onto the subagents even if no verified outgoing connection was found.

.PARAMETER SkipA2A
  Do not create/update the A2A connections (existing verified connections still keep RemoteAgent).

.PARAMETER ForceKnowledge
  Re-uploads knowledge files that already exist.

.PARAMETER ResponsePlanMode
  Agent mode of the incident response plan (default Review). Always applied to the DR plan; applied to the ops plan
  only when passed explicitly.
  Review: every incident thread is pinned to Review mode; each Azure write becomes a pending approval that only a
  human can grant in sre.azure.com (or Teams). It cannot be approved over REST or by typing "approve" in the chat.
  Autonomous: the agent executes its own writes. The investigator prompts still make it propose the change and wait
  for "approve" in the thread; once that is typed (portal chat or ./scripts/ask-agent.ps1) it runs the fix itself.
  Run without -ResponsePlanMode afterwards to put the ops plan back to Review.

.PARAMETER ReinvestigationCooldownHours
  Portal 'Alert reinvestigation cooldown' (merge window) on the incident response plans. A new alert matching the
  plan within this window is merged into the existing thread and starts NO new investigation. 0 turns it off (for
  back-to-back demos); omit to keep the default from the plan file (1 h).

.PARAMETER WriteApproval
  Ask (default): global tool access policy 'ask' on RunAzCliWriteCommands / RunKubectlWriteCommand on each agent, so a
  Review-mode investigation pauses with Approve/Deny before any Azure write. Autonomous plans do not raise an
  approval (observed 2026-12: the write ran 3 s after "approve" in the chat with the policy present).
  Off: removes those two entries (other policy entries are preserved).

.PARAMETER EnableReadinessSchedule
  Creates the daily scheduled task dr-readiness-daily (13:00 UTC) on the DR agent. Off by default to save active-flow
  agent units: each run is a full read-only investigation (~5-15 AAU). Without the switch the task is deleted if it
  exists; the dr-readiness subagent stays available on demand (chat or ./scripts/ask-agent.ps1).

.EXAMPLE
  ./scripts/configure-sre-agent.ps1
  ./scripts/configure-sre-agent.ps1 -Agent dr -EnableA2ATool
  ./scripts/configure-sre-agent.ps1 -Agent ops -SkipA2A -ResponsePlanMode Autonomous -ReinvestigationCooldownHours 0
  ./scripts/configure-sre-agent.ps1 -Agent ops -SkipA2A     # back to Review, cooldown 1 h
  ./scripts/configure-sre-agent.ps1 -Agent dr -EnableReadinessSchedule   # opt in to the daily readiness task
#>
[CmdletBinding()]
param(
    [ValidateSet('ops', 'dr', 'both')][string]$Agent = 'both',
    [string]$SubscriptionId,
    [switch]$SkipIfMissing,
    [switch]$EnableA2ATool,
    [switch]$SkipA2A,
    [switch]$ForceKnowledge,
    [ValidateSet('Review', 'Autonomous', 'ReadOnly')][string]$ResponsePlanMode = 'Review',
    [ValidateSet('Ask', 'Off')][string]$WriteApproval = 'Ask',
    [ValidateRange(0, 24)][int]$ReinvestigationCooldownHours = -1,
    [switch]$EnableReadinessSchedule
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

# Tools that change Azure resources: a global 'ask' tool access policy makes the agent pause for approval in Review mode.
$script:gatedWriteTools = @('RunAzCliWriteCommands', 'RunKubectlWriteCommand')

$readTools = @('RunAzCliReadCommands', 'QueryLogAnalyticsByWorkspaceId', 'QueryLogAnalyticsByResourceId', 'QueryAppInsightsByAppId', 'SearchMemory', 'SearchIncidentKnowledge')
$writeTools = @('RunAzCliReadCommands', 'RunAzCliWriteCommands', 'QueryLogAnalyticsByWorkspaceId', 'QueryLogAnalyticsByResourceId', 'QueryAppInsightsByAppId', 'SearchMemory', 'SearchIncidentKnowledge', 'ManageInvestigationRecord', 'PlotAreaChartWithCorrelation')

# ------------------------------------------------------- agent-to-agent ------
# A2A connections via the agent data plane (/api/v2/a2a/*, the API behind the portal's 'Agent to Agent' page):
#   receiver  PUT  incoming-connections/{tenantId}_{objectId}   (If-None-Match:* to create, If-Match:<etag> to update)
#   caller    POST outgoing-connections | PUT outgoing-connections/{id} (If-Match) | POST .../{id}/test (If-Match)
# The caller identity is each agent's user-assigned identity; Terraform grants it 'SRE Agent Agent-to-Agent Caller'
# on the other agent (azurerm_role_assignment.sre_a2a_caller).

function Invoke-A2A([string]$Method, [string]$Endpoint, [string]$Path, $Body, [hashtable]$Headers = @{}) {
    $h = @{ Authorization = "Bearer $(Get-SreToken)" } + $Headers
    $req = @{ Uri = "$($Endpoint.TrimEnd('/'))/api/v2/a2a/$Path"; Method = $Method; Headers = $h; TimeoutSec = 90; UseBasicParsing = $true }
    if ($null -ne $Body) { $req.Body = ($Body | ConvertTo-Json -Depth 10 -Compress); $req.ContentType = 'application/json' }
    $r = Invoke-WebRequest @req
    $etag = if ($r.Headers['ETag']) { "$(@($r.Headers['ETag'])[0])" } else { $null }
    $data = if ($r.Content) { $r.Content | ConvertFrom-Json } else { $null }
    return @{ data = $data; etag = $etag }
}

$a2aLinks = @(
    @{ caller = 'ops'; receiver = 'dr'; handler = 'dr-status'; name = 'dr-agent'
       description = "DR agent in Central US ($($o['sre_dr_agent_name'])). Consult (read-only) to ask whether there is a regional event in East US 2, which region currently serves the Orders API, and whether the DR region is ready to take traffic." }
    @{ caller = 'dr'; receiver = 'ops'; handler = 'ops-status'; name = 'ops-agent'
       description = "Primary-region operations agent in East US 2 ($($o['sre_ops_agent_name'])). Owns orders-api, the primary APIM, App Gateway agw-eus2, on-prem connectivity in East US 2 and the client app identity. Consult (read-only) for primary-side evidence and health before failover or failback; no answer is itself a regional-loss signal." }
)

$a2aReady = @{ ops = $false; dr = $false }
if ($Agent -eq 'both' -and -not $SkipA2A) {
    Write-Step 'Agent-to-Agent connections'
    $tenantId = (az account show --query tenantId -o tsv)
    foreach ($l in $a2aLinks) {
        $c = @{ name = "$($o["sre_$($l.caller)_agent_name"])"; ep = "$($o["sre_$($l.caller)_agent_endpoint"])".TrimEnd('/')
                oid = "$($o["sre_$($l.caller)_principal_id"])"; mi = "$($o["sre_$($l.caller)_uami_id"])" }
        $r = @{ name = "$($o["sre_$($l.receiver)_agent_name"])"; ep = "$($o["sre_$($l.receiver)_agent_endpoint"])".TrimEnd('/') }
        if (-not $c.oid -or -not $c.mi) { Write-Warn2 "$($c.name): missing Terraform output sre_$($l.caller)_principal_id / _uami_id - run terraform apply."; continue }
        try {
            # 0. The handler must exist on the receiver before the incoming connection can route to it ("The selected
            #    handler is unavailable" on a fresh agent). Handlers are read-only; the apply loop below re-upserts them.
            $hs = Get-Spec "subagents\$($l.handler).md"
            Set-ExtendedItem $r.ep 'agents' $hs.name 'ExtendedAgent' @{
                instructions = $hs.body; handoffDescription = $hs.description; handoffs = @(); tools = $readTools
                agentType = 'Autonomous'; temperature = 0.2; enableSkills = $true; allowedSkills = @()
            }

            # 1. Receiver approves the caller's UAMI and routes it to a scoped handler.
            $key = "$($tenantId.ToLower())_$($c.oid.ToLower())"
            $in = @{ caller = @{ tenantId = $tenantId; objectId = $c.oid }; handler = $l.handler; callerDisplayName = "$($c.name) (id-$($c.name))"; enabled = $true }
            $cur = (Invoke-A2A Get $r.ep 'incoming-connections').data.value | Where-Object { $_.callerKey -eq $key }
            $hdr = if ($cur) { @{ 'If-Match' = $cur.etag } } else { @{ 'If-None-Match' = '*' } }
            Invoke-A2A Put $r.ep "incoming-connections/$key" $in $hdr | Out-Null
            Write-Ok "$($r.name) incoming: $($c.name) UAMI $($c.oid) -> handler $($l.handler)"

            # 2. Caller adds the receiver's Agent Card URL, connecting as its UAMI.
            $out = @{ name = $l.name; description = $l.description; agentCardUrl = "$($r.ep)/.well-known/agent-card.json"; enabled = $true
                      authentication = @{ kind = 'managedIdentity'; identity = @{ type = 'mi_res_id'; value = $c.mi } } }
            $cur = @((Invoke-A2A Get $c.ep 'outgoing-connections').data) | Where-Object { $_.name -eq $l.name } | Select-Object -First 1
            if ($cur) {
                $etag = (Invoke-A2A Get $c.ep "outgoing-connections/$($cur.id)").etag
                $res = Invoke-A2A Put $c.ep "outgoing-connections/$($cur.id)" $out @{ 'If-Match' = $etag }
            } else { $res = Invoke-A2A Post $c.ep 'outgoing-connections' $out }

            # 3. Connection check: the caller fetches the receiver's Agent Card with its UAMI token (RBAC can lag a few minutes).
            $ok = $false
            for ($i = 1; $i -le 6 -and -not $ok; $i++) {
                $t = Invoke-A2A Post $c.ep "outgoing-connections/$($res.data.id)/test" $null @{ 'If-Match' = $res.etag }
                $res.etag = $t.etag
                if ($t.data.discovery.agentCard) { $ok = $true }
                else { Write-Warn2 "check $i/6: $($t.data.discovery.lastErrorCode) $($t.data.discovery.lastError) - retrying in 30s"; Start-Sleep 30 }
            }
            if ($ok) { Write-Ok "$($c.name) outgoing '$($l.name)' -> $($r.name): check passed"; $a2aReady[$l.caller] = $true }
            else { Write-Warn2 "$($c.name) outgoing '$($l.name)': check failed. Is 'Agent to Agent' enabled (Settings > Early access to features)?" }
        } catch {
            $d = if ($_.ErrorDetails) { $_.ErrorDetails.Message } else { "$_" }
            Write-Warn2 "A2A $($c.name) -> $($r.name) failed: $d"
            Write-Info 'Enable Settings > Early access to features on both agents, or create it in the portal (docs/AZURE-SRE-AGENT-SETUP.md section 4a).'
        }
    }
}
$state0 = Get-LabState
if ($Agent -eq 'both' -and -not $SkipA2A) {
    $state0['a2a'] = @{ opsToDr = $a2aReady.ops; drToOps = $a2aReady.dr; configuredAt = (Get-Date).ToUniversalTime().ToString('o') }
    Save-LabState $state0
} else {
    # Not (re)creating connections: keep RemoteAgent on subagents whose agent already has a verified outgoing connection.
    foreach ($k in $agents.Keys) {
        # The list omits discovery.agentCard; a verified connection has discovery.fetchedAt set and no lastError.
        try { $a2aReady[$k] = [bool](@((Invoke-A2A Get $agents[$k].endpoint 'outgoing-connections').data) | Where-Object { $_.enabled -and $_.discovery -and $_.discovery.fetchedAt -and -not $_.discovery.lastError }) }
        catch { }
    }
}

# RemoteAgent is added to a subagent when its agent has a working outgoing connection (or -EnableA2ATool forces it).
function Get-A2ATools([string]$Key) { if ($EnableA2ATool -or $a2aReady[$Key]) { @('RemoteAgent') } else { @() } }

$plan = @{
    dr  = @{
        prompts   = @('dr-lab-context', 'safety-rules')
        skills    = @('apim-regional-failover', 'api-probe-analysis', 'frontdoor-origin-health')
        subagents = @(
            @{ file = 'regional-failover'; tools = $writeTools + (Get-A2ATools 'dr'); skills = @('apim-regional-failover', 'api-probe-analysis', 'frontdoor-origin-health') }
            @{ file = 'dr-readiness'; tools = $readTools + @('PlotAreaChartWithCorrelation'); skills = @('api-probe-analysis', 'frontdoor-origin-health') }
            @{ file = 'dr-status'; tools = $readTools; skills = @('api-probe-analysis') }
            @{ file = 'app-incident-investigator-cus'; tools = $writeTools + (Get-A2ATools 'dr'); skills = @('api-probe-analysis') }
        )
        knowledge = @('dr-runbook.md', 'architecture-overview.md')
        tasks     = @(if ($EnableReadinessSchedule) { 'dr-readiness-daily' })
        triggers  = @('major-incident-p1')
    }
    ops = @{
        prompts   = @('dr-lab-context', 'safety-rules')
        skills    = @('api-probe-analysis')
        subagents = @(
            @{ file = 'app-incident-investigator'; tools = $writeTools + (Get-A2ATools 'ops'); skills = @('api-probe-analysis') }
            @{ file = 'ops-status'; tools = $readTools; skills = @('api-probe-analysis') }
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

    # Approval gate. Earlier the ops agent rolled back orders-api with approval = null; a global 'ask' tool access
    # policy is the deterministic gate for Review threads (the write becomes a pending approval that only a human can
    # grant in sre.azure.com or Teams - the approve REST route returns 405). Autonomous plans raise no approval.
    Write-Step "[$($ag.name)] Tool access policy (write approval: $WriteApproval)"
    try {
        $gUri = "$ep/api/v2/agent/settings/global"
        $g = Invoke-WebRequest -Uri $gUri -Headers @{ Authorization = "Bearer $(Get-SreToken)" } -TimeoutSec 60
        # The settings document is optimistic-concurrency protected: If-Match <ETag> to update, '*' only to create.
        $etag = "$($g.Headers.ETag)"; if (-not $etag) { $etag = '*' }
        $settings = $g.Content | ConvertFrom-Json
        if (-not $settings.PSObject.Properties['permissions']) { $settings | Add-Member permissions ([pscustomobject]@{}) }
        $perm = $settings.permissions
        $allow = @($perm.allow | Where-Object { $_ }); $deny = @($perm.deny | Where-Object { $_ })
        $ask = @($perm.ask | Where-Object { $_ -and $_ -notin $script:gatedWriteTools })
        if ($WriteApproval -eq 'Ask') { $ask += $script:gatedWriteTools }
        $settings.permissions = [ordered]@{ allow = @($allow); ask = @($ask); deny = @($deny) }
        Invoke-SreApi -Method Put -Endpoint $ep -Path '/api/v2/agent/settings/global' -Body $settings -Headers @{ 'If-Match' = $etag } | Out-Null
        Write-Ok "ask: $(if ($ask) { $ask -join ', ' } else { '(none)' })"
    } catch { Write-Warn2 "Could not set the tool access policy: $_ (portal: Settings > Permissions > Ask: $($script:gatedWriteTools -join ', '))" }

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
                # 'Autonomous' lets the subagent run its tools without per-call prompts; writes are still gated by
                # the global 'ask' tool access policy set above (-WriteApproval Ask), not by this field or Review mode.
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
                    agentPrompt = $s.body; agent = $s['agent']; agentMode = $(if ($PSBoundParameters.ContainsKey('ResponsePlanMode')) { $ResponsePlanMode } else { $s['agentMode'] ?? 'Review' }); isEnabled = $true
                }
                Write-Ok "$($s.name) ($($s['cronExpression']) UTC -> $($s['agent']))"
            } catch { Write-Warn2 "$($s.name): $_  (create it in the portal: Scheduled tasks > New, cron '$($s['cronExpression'])', subagent $($s['agent']))" }
        }
    }
    # Delete repo-defined tasks for this agent that are no longer in the plan (e.g. dr-readiness-daily without
    # -EnableReadinessSchedule). One-off tasks from run-agent-task.ps1 are not in sre-agent\scheduled-tasks and are kept.
    $managedTasks = @(Get-ChildItem (Join-Path $configDir 'scheduled-tasks') -Filter *.md -ErrorAction SilentlyContinue |
        ForEach-Object { Read-MarkdownSpec $_.FullName } | Where-Object { $_['targetAgent'] -eq $key } | ForEach-Object { $_.name })
    $staleTasks = @($managedTasks | Where-Object { $_ -notin @($p.tasks) })
    if ($staleTasks.Count) {
        try {
            foreach ($item in Get-ListItems (Invoke-SreApi -Method Get -Endpoint $ep -Path "$ext/scheduledtasks")) {
                $n = Get-ItemName $item
                if ($n -in $staleTasks) {
                    Invoke-SreApi -Method Delete -Endpoint $ep -Path "$ext/scheduledtasks/$n" | Out-Null
                    Write-Ok "deleted scheduled task '$n' (opt-in: -EnableReadinessSchedule)"
                }
            }
        } catch { Write-Warn2 "Could not list/clean scheduled tasks: $_" }
    }

    Write-Step "[$($ag.name)] Incident response plans"
    # A definition with titleContainsAny expands into one plan per token (each plan matches a single substring);
    # the plan is named after the token so the stale-plan cleanup below keeps exactly these.
    $wanted = @(foreach ($d in @($filterDefs[$key] ?? @())) {
        if ($d['titleContainsAny']) {
            foreach ($tok in @($d['titleContainsAny'])) { $c = @{} + $d; $c.Remove('titleContainsAny'); $c['name'] = $tok.TrimEnd('-'); $c['titleContains'] = $tok; $c }
        } else { $d }
    })
    foreach ($f in $wanted) {
        $props = @{
            incidentPlatform                  = 'AzMonitor'
            isEnabled                         = [bool]$f.isEnabled
            priorities                        = @($f.priorities)
            titleContains                     = $f.titleContains
            handlingAgent                     = $f.handlingAgent
            # DR always follows -ResponsePlanMode; the ops plan keeps its own default unless -ResponsePlanMode is passed.
            agentMode                         = if ($key -eq 'dr' -or $PSBoundParameters.ContainsKey('ResponsePlanMode')) { $ResponsePlanMode } else { $f.agentMode }
            maxAutomatedInvestigationAttempts = [int]($f.maxAutomatedInvestigationAttempts ?? 1)
            # Portal 'Alert reinvestigation cooldown'.
            mergeEnabled                      = if ($PSBoundParameters.ContainsKey('ReinvestigationCooldownHours')) { $ReinvestigationCooldownHours -gt 0 } else { [bool]($f.mergeEnabled ?? $true) }
            mergeWindowHours                  = if ($PSBoundParameters.ContainsKey('ReinvestigationCooldownHours') -and $ReinvestigationCooldownHours -gt 0) { $ReinvestigationCooldownHours } else { [int]($f.mergeWindowHours ?? 1) }
        }
        # The incident platform finishes provisioning after the agent: retry for up to ~2.5 minutes.
        try {
            Set-ExtendedItem $ep 'incidentFilters' $f.name 'IncidentFilter' $props -Retries 5
            Write-Ok "$($f.name): '$($f.titleContains)*' $($f.priorities -join '/') -> $($f.handlingAgent) ($($props.agentMode), cooldown $(if ($props.mergeEnabled) { "$($props.mergeWindowHours) h" } else { 'off' }))"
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
            agentMode = $(if ($PSBoundParameters.ContainsKey('ResponsePlanMode')) { $ResponsePlanMode } else { $s['agentMode'] ?? 'Review' }); isEnabled = $true; enabled = $true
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
    $state['sreAgents'][$key] = @{ name = $ag.name; endpoint = $ep; configuredAt = (Get-Date).ToUniversalTime().ToString('o'); a2aTool = [bool]($EnableA2ATool -or $a2aReady[$key]) }
}

$fresh = Get-LabState
$fresh['sreAgents'] = $state['sreAgents']
Save-LabState $fresh

# ----------------------------------------------------------- portal steps ----

$drVnetSubnet = "/subscriptions/$SubscriptionId/resourceGroups/$($o['rg_dr'])/providers/Microsoft.Network/virtualNetworks/$($o['dr_vnet_name'])/subnets/snet-sre-agent"

Write-Step 'Portal-only steps (https://sre.azure.com) - see docs/AZURE-SRE-AGENT-SETUP.md'
Write-Host @"
  1. Agent to Agent: configured by this script through the data-plane API (status above; state in .lab-state.json 'a2a').
     If a check failed: both agents > Settings > enable 'Early access to features', wait a few minutes, re-run.
     Test: $($o['sre_ops_agent_name']) > Agent Canvas > Test playground > dr-agent: "Is there a regional event in East US 2?"
     Review: each agent > Agent to Agent > Conversations (Incoming / Outgoing).

  2. VNet integration (DR agent egress into the DR VNet; outbound only)
     $($o['sre_dr_agent_name']) > Settings > Networking > Virtual network integration
          Subnet : snet-sre-agent (10.20.5.0/27) in $($o['dr_vnet_name'])
          Id     : $drVnetSubnet

  3. Monthly active-flow (AAU) limit: each agent > Settings > Billing - 500 AAU (USD 50, the minimum) covers a lab
     (investigation ~12-35 AAU, approved failover ~30-87 AAU, daily readiness task ~10 AAU). The always-on charge
     (4 AAU/agent-hour, ~USD 292/agent/month) is billed until the agent is deleted - stopping does not stop it.

  4. Approvals: incident threads run in Review mode - approve each write in the sre.azure.com thread (the Approve
     button; typing "approve" or calling the REST API does not grant it), or connect Microsoft Teams (Settings >
     Connectors). Approvers need the SRE Agent Administrator role on the agent. For an agent-executed fix without a
     portal click: -ResponsePlanMode Autonomous -ReinvestigationCooldownHours 0, then re-run without them.

  5. Remediation permissions (failover writes are opt-in): ./scripts/enable-sre-remediation.ps1
"@
Write-Ok 'SRE Agent configuration complete.'
