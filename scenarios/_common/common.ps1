#Requires -Version 7.2
# -----------------------------------------------------------------------------
# Shared helpers for the scenario scripts (inject / verify / reset).
# Dot-source from a scenario folder:  . "$PSScriptRoot\..\_common\common.ps1"
# -----------------------------------------------------------------------------

. (Join-Path $PSScriptRoot '..\..\scripts\lib\common.ps1')

$script:ChaosApi = '2024-01-01'
$script:ChaosRuleName = 'chaos-deny-apim-clients'
$script:FrontDoorDenyRuleName = 's05-deny-frontdoor'
$script:OnPremCidr = '10.0.0.0/16'
$script:PrimaryAgwSubnet = '10.10.6.0/24'

# Loads the Terraform outputs (cached in .lab-state.json) and pins the subscription for Invoke-Az.
function Get-LabOutputs([switch]$Refresh, [string[]]$Require) {
    $o = Get-TfOutputs -Refresh:$Refresh
    # The terraform output cache is fast; only pay for a 'terraform output' run when a needed key is missing.
    if (-not $Refresh -and $Require -and @($Require | Where-Object { -not $o[$_] }).Count) { $o = Get-TfOutputs -Refresh }
    Set-LabSubscription $o['subscription_id']
    return $o
}

function Write-ScenarioBanner {
    param([string]$Id, [string]$Title, [string]$Action, [string]$Simulates, [string]$Expected)
    $line = '=' * 78
    Write-Host ''
    Write-Host $line -ForegroundColor Magenta
    Write-Host ("  {0}  {1}  [{2}]" -f $Id, $Title, $Action) -ForegroundColor Magenta
    Write-Host $line -ForegroundColor Magenta
    if ($Simulates) { Write-Host "  Simulates : $Simulates" }
    if ($Expected) { Write-Host "  SRE Agent : $Expected" }
    Write-Host $line -ForegroundColor Magenta
}

function Get-ScenarioState([string]$Id) {
    $s = Get-LabState
    if ($s['scenarios'] -and $s['scenarios'][$Id]) { return $s['scenarios'][$Id] }
    return @{}
}

function Set-ScenarioState([string]$Id, [hashtable]$Values) {
    $s = Get-LabState
    if (-not $s['scenarios']) { $s['scenarios'] = @{} }
    $s['scenarios'][$Id] = $Values
    Save-LabState $s
}

# --------------------------------------------------------------- NSG rules ----

function Get-NsgRule([string]$ResourceGroup, [string]$Nsg, [string]$Name) {
    # Chaos Studio's NSG Security Rule fault appends a suffix (e.g. 'FakeRule') to the configured name,
    # so match the exact name first and then any rule that starts with it.
    $rules = Invoke-Az @('network', 'nsg', 'rule', 'list', '-g', $ResourceGroup, '--nsg-name', $Nsg) -AllowFail
    if (-not $rules) { return $null }
    $exact = @($rules | Where-Object { $_['name'] -eq $Name })
    if ($exact.Count) { return $exact[0] }
    $prefixed = @($rules | Where-Object { ([string]$_['name']).StartsWith($Name) })
    if ($prefixed.Count) { return $prefixed[0] }
    return $null
}

function Add-NsgDenyRule {
    param(
        [Parameter(Mandatory)][string]$ResourceGroup,
        [Parameter(Mandatory)][string]$Nsg,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string[]]$SourcePrefixes,
        [int]$Priority = 100,
        [string]$Description = 'DR lab fault injection'
    )
    if (Get-NsgRule $ResourceGroup $Nsg $Name) { Write-Ok "NSG rule $Nsg/$Name already present"; return }
    $azArgs = @('network', 'nsg', 'rule', 'create', '-g', $ResourceGroup, '--nsg-name', $Nsg, '-n', $Name,
        '--priority', "$Priority", '--direction', 'Inbound', '--access', 'Deny', '--protocol', '*',
        '--source-address-prefixes') + $SourcePrefixes + @('--source-port-ranges', '*',
        '--destination-address-prefixes', '*', '--destination-port-ranges', '*', '--description', $Description)
    Invoke-Az $azArgs | Out-Null
    Write-Ok "NSG rule $Nsg/$Name created (prio $Priority, Deny from $($SourcePrefixes -join ', '))"
}

function Remove-NsgRuleIfExists([string]$ResourceGroup, [string]$Nsg, [string]$Name) {
    $rule = Get-NsgRule $ResourceGroup $Nsg $Name
    if (-not $rule) { Write-Ok "NSG rule $Nsg/$Name not present"; return }
    $actual = [string]$rule['name']
    Invoke-Az @('network', 'nsg', 'rule', 'delete', '-g', $ResourceGroup, '--nsg-name', $Nsg, '-n', $actual) -Raw | Out-Null
    Write-Ok "NSG rule $Nsg/$actual deleted"
}

# ------------------------------------------------------------ Chaos Studio ----

function Get-ChaosLatestExecution([string]$ExperimentId) {
    $r = Invoke-AzRest -Method get -Url "$ExperimentId/executions?api-version=$script:ChaosApi" -AllowFail
    if (-not $r -or -not $r['value']) { return $null }
    return @($r['value'] | Sort-Object { [string]$_['properties']['startedAt'] } -Descending)[0]
}

function Test-ChaosRunning([string]$ExperimentId) {
    $e = Get-ChaosLatestExecution $ExperimentId
    return [bool]($e -and $e['properties']['status'] -in 'Running', 'PreProcessingQueued', 'PostProcessingQueued', 'Queued', 'Starting')
}

function Start-ChaosExperiment([string]$ExperimentId) {
    if (Test-ChaosRunning $ExperimentId) { Write-Ok 'Chaos experiment already running'; return }
    Invoke-AzRest -Method post -Url "$ExperimentId/start?api-version=$script:ChaosApi" | Out-Null
    Write-Ok "Chaos experiment started: $($ExperimentId.Split('/')[-1])"
}

function Stop-ChaosExperiment([string]$ExperimentId) {
    if (-not $ExperimentId) { return }
    if (-not (Test-ChaosRunning $ExperimentId)) { Write-Ok 'No running chaos experiment'; return }
    Invoke-AzRest -Method post -Url "$ExperimentId/cancel?api-version=$script:ChaosApi" -AllowFail | Out-Null
    Write-Ok 'Chaos experiment cancel requested (Chaos Studio rolls the NSG rule back)'
}

# ---------------------------------------------------------------- Peerings ----

function Set-PeeringAccess([hashtable]$Outputs, [bool]$Allow) {
    $v = if ($Allow) { 'true' } else { 'false' }
    $pairs = @(
        @{ rg = $Outputs['rg_onprem']; vnet = $Outputs['onprem_vnet_name']; name = $Outputs['peering_onprem_to_primary'] }
        @{ rg = $Outputs['rg_primary']; vnet = $Outputs['primary_vnet_name']; name = $Outputs['peering_primary_to_onprem'] }
    )
    foreach ($p in $pairs) {
        Invoke-Az @('network', 'vnet', 'peering', 'update', '-g', $p.rg, '--vnet-name', $p.vnet, '-n', $p.name, '--set', "allowVirtualNetworkAccess=$v") | Out-Null
        Write-Ok "Peering $($p.vnet)/$($p.name): allowVirtualNetworkAccess=$v"
    }
}

# --------------------------------------------------- Simulated Service Health ----

function Send-SimulatedServiceHealth {
    param([hashtable]$Outputs, [string]$TrackingId, [ValidateSet('Active', 'Resolved')][string]$Status, [string]$Title, [string]$Description,
        [string]$Region = 'eastus2', [string]$Services = 'API Management, Container Apps, Virtual Network', [string]$Severity = 'Incident')
    $row = [ordered]@{
        TimeGenerated = (Get-Date).ToUniversalTime().ToString('o')
        TrackingId    = $TrackingId
        Region        = $Region
        Services      = $Services
        Status        = $Status
        Severity      = $Severity
        Title         = $Title
        Description   = $Description
    }
    Send-LogsIngestion -DceEndpoint (Get-RequiredOutput $Outputs 'dce_ingest_endpoint') -DcrImmutableId (Get-RequiredOutput $Outputs 'dcr_immutable_id') `
        -Stream 'Custom-SimulatedServiceHealth_CL' -Rows @($row)
    Write-Ok "SimulatedServiceHealth_CL <- $Status $Severity $TrackingId ($Region)"
}

# ------------------------------------------------------------ Observability ----


# Any date (string or DateTime/DateTimeOffset) as 'yyyy-MM-dd HH:mm' UTC, so tables never mix local and UTC times.
function Format-LabUtc($Value) {
    if ($null -eq $Value -or "$Value" -eq '') { return '' }
    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime.ToString('yyyy-MM-dd HH:mm') }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString('yyyy-MM-dd HH:mm') }
    return ([datetimeoffset]::Parse([string]$Value, [cultureinfo]::InvariantCulture)).UtcDateTime.ToString('yyyy-MM-dd HH:mm')
}

# Every alert (Alerts Management) in the subscription for the last $TimeRange, all pages, newest first.
# nextLink is an absolute URL with '&'-joined query parameters; it is split into -UrlParameters because an
# '&' inside an az rest --url breaks on Windows (cmd.exe treats it as a command separator).
function Get-LabAlerts([ValidateSet('1h', '1d', '7d', '30d')][string]$TimeRange = '1h') {
    $sub = Get-LabSubscriptionId
    $url = "/subscriptions/$sub/providers/Microsoft.AlertsManagement/alerts?api-version=2019-05-05-preview"
    $params = @("timeRange=$TimeRange", 'pageCount=250', 'sortBy=startDateTime', 'sortOrder=desc')
    $all = [System.Collections.Generic.List[object]]::new()
    for ($page = 0; $page -lt 10; $page++) {
        $r = Invoke-AzRest -Method get -Url $url -UrlParameters $params -AllowFail
        if (-not $r) { break }
        foreach ($a in @($r['value'])) { if ($a) { $all.Add($a) } }
        $next = [string]$r['nextLink']
        if (-not $next) { break }
        $u = [uri]$next
        $url = $u.AbsolutePath
        $params = @($u.Query.TrimStart('?').Split('&') | Where-Object { $_ } | ForEach-Object { [uri]::UnescapeDataString($_) })
    }
    return @($all | ForEach-Object {
            $e = $_['properties']['essentials']
            $rule = ([string]$e['alertRule']).Split('/')[-1]
            [pscustomobject]@{
                Id        = ([string]$_['id']).Split('/')[-1]
                Name      = [string]$_['name']
                Rule      = $rule
                Severity  = $e['severity']
                Condition = $e['monitorCondition']
                State     = $e['alertState']
                Fired     = $e['startDateTime']
                Resolved  = $e['monitorConditionResolvedDateTime']
            }
        })
}

# Alerts whose name or rule starts with $Prefix, in the last $TimeRange (all pages). Pass -From to filter an
# already-fetched Get-LabAlerts result instead of calling the API again.
function Get-FiredAlerts([string]$Prefix = 'dr-lab-', [ValidateSet('1h', '1d', '7d', '30d')][string]$TimeRange = '1h', [object[]]$From) {
    $src = if ($PSBoundParameters.ContainsKey('From')) { @($From) } else { @(Get-LabAlerts $TimeRange) }
    return @($src | Where-Object { $_ -and ($_.Name -like "$Prefix*" -or $_.Rule -like "$Prefix*") } |
            Select-Object Id, Name, Severity, Condition, State, Fired, Resolved)
}

# A stateful log alert raises ONE alert and stays monitorCondition=Fired until the condition has been clear for
# three 5-minute evaluations (~20-30 min after the errors stop). While it is Fired, a re-inject raises NO new alert,
# so the SRE Agent gets no new incident. Closing the alert (alertState) does not re-arm it. Call this at inject.
function Test-AlertRearmed([string]$Prefix) {
    Test-MergeWindow $Prefix | Out-Null
    $stuck = @(Get-FiredAlerts $Prefix '1d' | Where-Object { $_.Condition -eq 'Fired' })
    if (-not $stuck.Count) { Write-Ok "Alert rule $Prefix* is armed (no Fired alert): the inject will raise a new incident"; return $true }
    foreach ($a in $stuck) {
        $age = [int]((Get-Date).ToUniversalTime() - ([datetime]$a.Fired).ToUniversalTime()).TotalMinutes
        Write-Warn2 "$($a.Name) is still Fired (raised $age min ago, state $($a.State)). Azure Monitor will NOT raise a new alert"
    }
    Write-Warn2 '  for this inject until it auto-resolves (~20-30 min after the errors stopped). The fault and the errors are real, but the'
    Write-Warn2 '  SRE Agent gets no new incident: wait for monitorCondition=Resolved (docs/TROUBLESHOOTING.md#alerts), or ask the agent directly.'
    return $false
}

# Alert reinvestigation cooldown (response plan mergeWindowHours, 1 h in the lab): a new alert from a rule whose last
# investigation started inside the window is Acknowledged and merged into that thread with no new messages, so a
# back-to-back re-run looks like "alert fired, agent silent". Warn before the inject instead of after.
function Test-MergeWindow([string]$Prefix) {
    $o = Get-LabOutputs; $hit = @()
    foreach ($a in 'ops', 'dr') {
        $ep = $o["sre_${a}_agent_endpoint"]; if (-not $ep) { continue }
        try {
            $plans = @((Invoke-SreApi -Method Get -Endpoint $ep -Path '/api/v2/extendedAgent/incidentFilters').value)
            $win = @($plans | Where-Object { $_.properties.mergeEnabled -ne $false } | ForEach-Object { [int]($_.properties.mergeWindowHours ?? 1) } | Measure-Object -Maximum).Maximum
            if (-not $win) { continue }
            $cut = (Get-Date).ToUniversalTime().AddHours(-$win).AddMinutes(-15)
            $hit += @((Invoke-SreApi -Method Get -Endpoint $ep -Path '/api/v1/threads?top=1000').value | Where-Object {
                    "$($_.title)" -like "*] $Prefix*" -and ([datetimeoffset]$_.createdTimestamp).UtcDateTime -gt $cut } |
                ForEach-Object { [pscustomobject]@{ Agent = $o["sre_${a}_agent_name"]; Title = $_.title; Started = ([datetimeoffset]$_.createdTimestamp).UtcDateTime; Window = $win } })
        } catch { Write-Info "Could not check the reinvestigation cooldown on ${a}: $_" }
    }
    if (-not $hit.Count) { return $true }
    foreach ($h in $hit) {
        $free = $h.Started.AddHours($h.Window).AddMinutes(15)
        Write-Warn2 "$($h.Agent) investigated '$($h.Title)' at $($h.Started.ToString('HH:mm'))Z: a new alert from that rule before ~$($free.ToString('HH:mm'))Z is merged into it (cooldown $($h.Window) h) and NO new investigation runs."
    }
    Write-Warn2 '  Wait, or for back-to-back runs: ./scripts/configure-sre-agent.ps1 -Agent both -ReinvestigationCooldownHours 0 (re-run without it afterwards).'
    return $false
}

# Closes this scenario's open alerts (alertState New/Acknowledged -> Closed) after a reset.
# Azure Monitor keeps two fields: monitorCondition (Fired/Resolved) is system-owned and
# auto-resolves (stateful log alert, 5-min frequency: three clean evaluations, ~20-30 min
# after the fix), while alertState is a workflow field. The SRE Agent sets it to
# Acknowledged when it picks up the incident and nothing ever closes it automatically.
function Close-LabAlerts([string]$Prefix, [ValidateSet('1h', '1d', '7d', '30d')][string]$TimeRange = '1d') {
    $open = @(Get-FiredAlerts $Prefix $TimeRange | Where-Object { $_.State -ne 'Closed' })
    if (-not $open.Count) { Write-Ok "No open $Prefix* alerts to close"; return }
    $sub = Get-LabSubscriptionId
    foreach ($a in $open) {
        $r = Invoke-AzRest -Method post -Url "/subscriptions/$sub/providers/Microsoft.AlertsManagement/alerts/$($a.Id)/changestate?api-version=2019-05-05-preview" `
            -UrlParameters @('newState=Closed') -AllowFail
        if ($r) { Write-Ok "Closed alert $($a.Name) (was $($a.State); condition $($a.Condition))" }
        else { Write-Warn2 "Could not close alert $($a.Name) - close it in the portal (Monitor > Alerts > Change state)" }
    }
}

function Get-AcaEnvValue([string]$ResourceGroup, [string]$App, [string]$Name) {
    $envs = Invoke-Az @('containerapp', 'show', '-g', $ResourceGroup, '-n', $App, '--query', 'properties.template.containers[0].env')
    $hit = @($envs | Where-Object { $_['name'] -eq $Name })
    if ($hit.Count) { return [string]$hit[0]['value'] }
    return $null
}

function Get-OnPremVmTarget([hashtable]$Outputs) {
    return @{ ResourceGroup = (Get-RequiredOutput $Outputs 'rg_onprem'); VmName = (Get-RequiredOutput $Outputs 'onprem_vm_name') }
}

# ------------------------------------------------------------ Load generator ----

# Starts consumer load from the on-prem VM (systemd unit lab-load running scenarios/_common/load.sh)
# for $Minutes, so the regional APIM gateway logs carry enough calls for the app-lab-* alerts.
function Start-VmLoad([hashtable]$Outputs, [int]$Minutes = 30, [double]$SleepSeconds = 0.5) {
    $vm = Get-OnPremVmTarget $Outputs
    $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $PSScriptRoot 'load.sh')))
    $script = @"
mkdir -p /opt/lab
echo '$b64' | base64 -d | tr -d '\r' > /opt/lab/load.sh
chmod 755 /opt/lab/load.sh
systemctl stop lab-load 2>/dev/null; systemctl reset-failed lab-load 2>/dev/null
systemd-run --unit=lab-load --property=RuntimeMaxSec=$($Minutes * 60) --setenv=LOAD_SLEEP=$SleepSeconds /opt/lab/load.sh
sleep 3; systemctl is-active lab-load
"@
    $out = Invoke-VmRunCommand -ResourceGroup $vm.ResourceGroup -VmName $vm.VmName -Script $script
    if ($out -notmatch 'active') { throw "lab-load did not start on $($vm.VmName): $out $script:LastRunCommandStderr" }
    Write-Ok "Load generator running on $($vm.VmName) for $Minutes min (unit lab-load)"
}

function Stop-VmLoad([hashtable]$Outputs) {
    $vm = Get-OnPremVmTarget $Outputs
    $out = Invoke-VmRunCommand -ResourceGroup $vm.ResourceGroup -VmName $vm.VmName -Script 'systemctl stop lab-load 2>/dev/null; systemctl reset-failed lab-load 2>/dev/null; systemctl is-active lab-load || true'
    Write-Ok "Load generator stopped on $($vm.VmName) ($($out.Trim()))"
}

function Get-VmLoadStatus([hashtable]$Outputs) {
    $vm = Get-OnPremVmTarget $Outputs
    return (Invoke-VmRunCommand -ResourceGroup $vm.ResourceGroup -VmName $vm.VmName -Script 'systemctl is-active lab-load || true; journalctl -u lab-load -n 2 --no-pager -o cat 2>/dev/null || true').Trim()
}

# Orders API traffic through one region's APIM, from its gateway logs (ResponseCode mix + p95 latency).
function Get-OrdersGatewaySummary([hashtable]$Outputs, [ValidateSet('primary', 'dr')][string]$Region = 'primary', [int]$Minutes = 15) {
    $apim = if ($Region -eq 'primary') { $Outputs['apim_primary_name'] } else { $Outputs['apim_dr_name'] }
    $q = @"
ApiManagementGatewayLogs
| where TimeGenerated > ago(${Minutes}m)
| where _ResourceId endswith "/service/$($apim.ToLower())" and ApiId == "orders-api"
| summarize Calls = count(), OK = countif(ResponseCode < 400), E5xx = countif(ResponseCode >= 500),
            App5xx = countif(ResponseCode >= 500 and BackendResponseCode >= 500), T429 = countif(ResponseCode == 429),
            P95ms = round(percentile(iff(BackendResponseCode > 0, TotalTime, long(null)), 95), 0) by OperationId
| order by OperationId asc
"@
    return @(Invoke-LawQuery -WorkspaceId (Get-RequiredOutput $Outputs 'law_customer_id') -Query $q -Timespan 'PT2H')
}

function Get-GetOrderPolicyUrl([hashtable]$Outputs) {
    $sub = Get-LabSubscriptionId
    return "/subscriptions/$sub/resourceGroups/$($Outputs['rg_primary'])/providers/Microsoft.ApiManagement/service/$($Outputs['apim_primary_name'])/apis/orders-api/operations/getOrder/policies/policy?api-version=2022-08-01"
}

# Removes every FAULT_* env var from the primary orders-api (and optionally restores APP_VERSION) in ONE update.
# -NoWait starts the update and returns the revision it replaces (or $null when nothing changed), so the caller can
# overlap other slow work (the VM run-command) and then call Wait-AcaRevisionReady.
function Reset-AcaFaults([hashtable]$Outputs, [string]$App = 'orders-api', [string]$AppVersion, [switch]$NoWait) {
    $show = Invoke-Az @('containerapp', 'show', '-g', $Outputs['rg_primary'], '-n', $App)
    $envs = $show['properties']['template']['containers'][0]['env']
    $faults = @($envs | Where-Object { ([string]$_['name']).StartsWith('FAULT_') } | ForEach-Object { [string]$_['name'] })
    $current = @($envs | Where-Object { $_['name'] -eq 'APP_VERSION' } | ForEach-Object { [string]$_['value'] })
    $needVersion = $AppVersion -and ($current -notcontains $AppVersion)
    if (-not $faults.Count -and -not $needVersion) { Write-Ok "Primary $App already at baseline (no FAULT_* vars$(if ($AppVersion) { ", APP_VERSION=$AppVersion" }))"; return $null }
    $azArgs = @('containerapp', 'update', '-g', $Outputs['rg_primary'], '-n', $App)
    if ($faults.Count) { $azArgs += '--remove-env-vars'; $azArgs += $faults }
    if ($needVersion) { $azArgs += @('--set-env-vars', "APP_VERSION=$AppVersion") }
    if ($NoWait) { $azArgs += '--no-wait' }
    Invoke-Az $azArgs | Out-Null
    Write-Ok "Primary $App reset$(if ($NoWait) { ' started' }): removed [$($faults -join ', ')]$(if ($needVersion) { "; APP_VERSION -> $AppVersion" })"
    return [string]$show['properties']['latestRevisionName']
}

# Waits until a container app update has produced a new, ready revision (after an 'az containerapp update --no-wait').
function Wait-AcaRevisionReady([string]$ResourceGroup, [string]$App, [string]$PreviousRevision, [int]$TimeoutSeconds = 420) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        $s = Invoke-Az @('containerapp', 'show', '-g', $ResourceGroup, '-n', $App, '--query',
            '{state:properties.provisioningState, latest:properties.latestRevisionName, ready:properties.latestReadyRevisionName}') -AllowFail
        if ($s -and $s['state'] -eq 'Succeeded' -and $s['latest'] -and $s['latest'] -ne $PreviousRevision -and $s['ready'] -eq $s['latest']) {
            Write-Ok "$App revision $($s['latest']) is ready"; return [string]$s['latest']
        }
        if ($s -and $s['state'] -eq 'Failed') { throw "$App update failed (provisioningState=Failed, latest revision $($s['latest']))" }
        Start-Sleep -Seconds 10
    } while ((Get-Date) -lt $deadline)
    throw "$App did not get a ready revision within $TimeoutSeconds s (previous $PreviousRevision)"
}

# Starts an env-var update on the primary app without waiting, so a VM run-command can run meanwhile.
# Returns the revision being replaced, or $null when every value is already set (no new revision would be created).
function Start-AcaEnvUpdate([hashtable]$Outputs, [string]$App, [string[]]$SetEnvVars) {
    $show = Invoke-Az @('containerapp', 'show', '-g', $Outputs['rg_primary'], '-n', $App)
    $envs = @($show['properties']['template']['containers'][0]['env'])
    $changed = @($SetEnvVars | Where-Object {
            $k, $v = $_ -split '=', 2
            -not ($envs | Where-Object { $_['name'] -eq $k -and [string]$_['value'] -eq $v })
        })
    if (-not $changed.Count) { Write-Ok "$App already has $($SetEnvVars -join ' ') (no new revision)"; return $null }
    Invoke-Az (@('containerapp', 'update', '-g', $Outputs['rg_primary'], '-n', $App, '--no-wait', '--set-env-vars') + $SetEnvVars) | Out-Null
    return [string]$show['properties']['latestRevisionName']
}

# Shared verify output for the in-region scenarios (S06-S08).
# $AlertPrefix is the scenario's own rule (e.g. app-lab-orders-5xx-eus2): only a Fired alert raised after the inject counts;
# older Fired alerts are flagged as stale (they block a new alert), Resolved/Closed ones are history.
function Show-InRegionStatus([hashtable]$Outputs, [string]$Id, [string]$Title, [int]$Minutes = 15, [string[]]$EnvNames = @('APP_VERSION'),
    [string]$AlertPrefix = 'app-lab-', [switch]$CheckLoad) {
    $app = if ($Outputs['aca_app_name']) { $Outputs['aca_app_name'] } else { 'orders-api' }
    Write-ScenarioBanner -Id $Id -Title $Title -Action 'verify' -Simulates 'In-region incident in East US 2 (ops agent, fix in place).' `
        -Expected "$AlertPrefix* alert fired for eus2, NO dr-lab-* alert, probes and Front Door stay on East US 2."
    $st = Get-ScenarioState $Id
    $injectedAt = if ($st['injectedAt'] -and -not $st['resetAt']) { ([datetime]$st['injectedAt']).ToUniversalTime() } else { $null }
    Write-Step 'Primary orders-api'
    $show = Invoke-Az @('containerapp', 'show', '-g', $Outputs['rg_primary'], '-n', $app)
    $envs = $show['properties']['template']['containers'][0]['env']
    Write-Info "Latest revision: $($show['properties']['latestRevisionName'])"
    foreach ($n in (@($EnvNames) + @($envs | Where-Object { ([string]$_['name']).StartsWith('FAULT_') } | ForEach-Object { $_['name'] }) | Select-Object -Unique)) {
        $v = @($envs | Where-Object { $_['name'] -eq $n } | ForEach-Object { $_['value'] })
        Write-Info ("{0,-18} = {1}" -f $n, $(if ($v.Count) { $v[0] } else { '(not set)' }))
    }
    if ($CheckLoad) { Write-Step 'Load generator (on-prem VM)'; Write-Info (Get-VmLoadStatus $Outputs) }
    # Only count traffic since the inject, so a previous scenario's tail (e.g. S08 429s) does not show up in this table.
    $gwMin = $Minutes
    if ($injectedAt) { $gwMin = [Math]::Max(3, [Math]::Min($Minutes, [int][Math]::Ceiling(((Get-Date).ToUniversalTime() - $injectedAt).TotalMinutes))) }
    Write-Step "Orders API through apim-eus2 (gateway logs, last $gwMin min)"
    $g = @(Get-OrdersGatewaySummary $Outputs 'primary' $gwMin)
    if ($g.Count) { $g | ForEach-Object { [pscustomobject]$_ } | Format-Table OperationId, Calls, OK, E5xx, T429, P95ms -AutoSize | Out-String -Width 200 | Write-Host }
    else { Write-Warn2 "No gateway-log rows yet (ingestion lag 2-5 min). Is the load running? Re-run with -CheckLoad to ask the VM." }
    Write-Step "ApiProbe_CL (last $Minutes min) - must stay green: this is NOT a regional outage"
    $p = @(Get-ProbeSummary $Outputs $Minutes)
    $p | ForEach-Object { [pscustomobject]$_ } | Format-Table Target, Total, Ok, Failed, ApimRegion -AutoSize | Out-String -Width 200 | Write-Host
    Write-Step "Alerts (last day): $AlertPrefix* and dr-lab-*"
    $all = @(Get-LabAlerts '1d')
    $mine = @(Get-FiredAlerts $AlertPrefix -From $all)
    $current = @($mine | Where-Object { $_.Condition -eq 'Fired' -and $injectedAt -and ([datetime]$_.Fired).ToUniversalTime() -ge $injectedAt.AddMinutes(-1) })
    $stale = @($mine | Where-Object { $_.Condition -eq 'Fired' -and -not ($current | Where-Object Id -eq $_.Id) })
    if ($mine.Count) { $mine | Select-Object -First 6 | Format-Table -AutoSize | Out-String -Width 200 | Write-Host }
    if ($current.Count) { Write-Ok "$($current[0].Name) fired at $(([datetime]$current[0].Fired).ToUniversalTime().ToString('HH:mm')) UTC for this inject (state $($current[0].State))" }
    elseif ($stale.Count -and $injectedAt) { Write-Warn2 "$($stale[0].Name) is still Fired from BEFORE this inject: no new alert/incident until it auto-resolves (docs/TROUBLESHOOTING.md#alerts)." }
    elseif ($injectedAt) {
        $mins = [int]((Get-Date).ToUniversalTime() - $injectedAt).TotalMinutes
        if ($mins -lt 15) { Write-Info "No $AlertPrefix* alert yet ($mins min since inject; expect it at ~5-12 min)." } else { Write-Warn2 "No $AlertPrefix* alert $mins min after inject - check the load and docs/TROUBLESHOOTING.md#alerts." }
    } else { Write-Info "Scenario not injected (or reset): $(@($mine | Where-Object Condition -eq 'Fired').Count) Fired $AlertPrefix* alert(s)." }
    $dr = @(Get-FiredAlerts 'dr-lab-' -From $all | Where-Object { $_.Condition -eq 'Fired' })
    if ($dr.Count) { $dr | Format-Table -AutoSize | Out-String -Width 200 | Write-Host; Write-Fail "$($dr.Count) Fired dr-lab-* alert(s) - this scenario should not trip DR alerts" } else { Write-Ok 'No Fired dr-lab-* alerts (expected)' }
    $since = if ($injectedAt) { $injectedAt } else { (Get-Date).ToUniversalTime().AddMinutes(-[Math]::Max($Minutes, 180)) }
    Write-Step "Changes made by an SRE agent in $($Outputs['rg_primary']) since $($since.ToString('HH:mm')) UTC (activity log)"
    $w = @(Get-AgentWrites $Outputs $Outputs['rg_primary'] $since)
    if ($w.Count) {
        $w | Format-Table Time, Agent, Operation, Resource -AutoSize | Out-String -Width 200 | Write-Host
        Write-Warn2 "An SRE agent changed the environment (e.g. rolled back the release): that is why the errors stopped. Check its thread: approved there (Review: Approve button; Autonomous: 'approve' in the chat), or unattended if the ask policy was off."
    } elseif ($injectedAt) { Write-Ok 'No agent writes - the fault is still in place until someone approves the proposed fix (or you run reset.ps1).' }
    else { Write-Ok 'No agent writes in this window.' }
    Test-ApprovalGate $Outputs | Out-Null
}

# Is the ops agent gated? With the 'ask' policy set by configure-sre-agent.ps1, a Review-mode thread turns every Azure
# write into an approval that only a human can grant in sre.azure.com / Teams. An Autonomous response plan raises no
# approval: the agent runs the fix itself once "approve" is typed in its thread (or unprompted, if its prompt allows).
function Test-ApprovalGate([hashtable]$Outputs, [string]$AgentKey = 'ops') {
    $ep = $Outputs["sre_${AgentKey}_agent_endpoint"]; $name = $Outputs["sre_${AgentKey}_agent_name"]
    if (-not $ep) { return $true }
    try { $perm = (Invoke-SreApi -Method Get -Endpoint $ep -Path '/api/v2/agent/settings/global').permissions }
    catch { Write-Warn2 "Could not read the tool access policy of ${name}: $_"; return $false }
    $plans = @()
    try { $plans = @((Invoke-SreApi -Method Get -Endpoint $ep -Path '/api/v2/extendedAgent/incidentFilters').value | ForEach-Object { $_ }) } catch { }
    $auto = @($plans | Where-Object { $_.properties.agentMode -eq 'Autonomous' } | ForEach-Object { $_.name })
    $noMerge = @($plans | Where-Object { $_.properties.mergeEnabled -eq $false } | ForEach-Object { $_.name })
    if ($noMerge.Count) { Write-Info "Reinvestigation cooldown off on $($noMerge -join ', '): every alert opens a new thread." }
    if ($auto.Count) {
        Write-Warn2 "Response plan $($auto -join ', ') on $name is Autonomous: the agent executes the fix itself (no portal approval)."
        Write-Warn2 '  Back to Review afterwards: ./scripts/configure-sre-agent.ps1 -Agent ops -SkipA2A'
        return $false
    }
    $gated = ('RunAzCliWriteCommands' -in @($perm.ask)) -and -not (@($perm.allow) | Where-Object { 'RunAzCliWriteCommands' -like $_ })
    if ($gated) { Write-Ok "Approval gate on: $name proposes the fix and waits for Approve in sre.azure.com (Review mode + 'ask' on RunAzCliWriteCommands)." }
    else {
        Write-Warn2 "No approval gate on ${name}: with the remediation roles (enable-sre-remediation.ps1) it fixes the incident by itself"
        Write-Warn2 '  ~5-10 min after the alert, and the errors stop. Restore the gate: ./scripts/configure-sre-agent.ps1 (default -WriteApproval Ask).'
    }
    return $gated
}

# Successful Azure writes/deletes made by either SRE agent's identities in a resource group since $Since (UTC).
function Get-AgentWrites([hashtable]$Outputs, [string]$ResourceGroup, [datetime]$Since) {
    $ids = @{}
    foreach ($k in 'ops', 'dr') {
        foreach ($n in "sre_${k}_principal_id", "sre_${k}_system_principal_id") { if ($Outputs[$n]) { $ids[([string]$Outputs[$n]).ToLower()] = $Outputs["sre_${k}_agent_name"] } }
    }
    if (-not $ids.Count) { return @() }
    $ev = @(Invoke-Az @('monitor', 'activity-log', 'list', '-g', $ResourceGroup, '--start-time', $Since.ToString('yyyy-MM-ddTHH:mm:ssZ'), '--max-events', '1000') -AllowFail)
    return @($ev | Where-Object {
            $_ -and $_['caller'] -and $ids.ContainsKey(([string]$_['caller']).ToLower()) -and
            $_['status']['value'] -in @('Succeeded', 'Accepted') -and ([string]$_['operationName']['value']) -match '/(write|delete|action)$'
        } | ForEach-Object {
            [pscustomobject]@{
                Time      = ([datetime]$_['eventTimestamp']).ToUniversalTime().ToString('HH:mm:ss')
                Agent     = $ids[([string]$_['caller']).ToLower()]
                Operation = $_['operationName']['value']
                Resource  = ([string]$_['resourceId']).Split('/')[-1]
            }
        } | Sort-Object Time, Operation, Resource -Unique)
}

# Zone posture of the request path per region (S09). Read-only.
# App Gateway v2 and Standard public IPs in AZ regions are zone-redundant unless pinned to a single zone.
function Get-PlatformZoneVerdict([object[]]$Zones) {
    $n = @($Zones).Count
    if ($n -eq 1) { return 'no (pinned to one zone)' }
    if ($n -ge 2) { return 'yes' }
    return 'yes (platform default)'
}

function Get-ZonePosture([hashtable]$Outputs) {
    $rows = [System.Collections.Generic.List[object]]::new()
    $fmt = { param($z) $a = @($z | Where-Object { $_ }); if ($a.Count) { $a -join ',' } else { 'none (regional)' } }
    foreach ($r in @(@{ n = 'East US 2'; rg = $Outputs['rg_primary']; agw = $Outputs['agw_primary_name']; apim = $Outputs['apim_primary_name'] },
            @{ n = 'Central US'; rg = $Outputs['rg_dr']; agw = $Outputs['agw_dr_name']; apim = $Outputs['apim_dr_name'] })) {
        $agw = Invoke-Az @('network', 'application-gateway', 'show', '-g', $r.rg, '-n', $r.agw, '--query', '{sku:sku.name,cap:autoscaleConfiguration,zones:zones,pip:frontendIPConfigurations[0].publicIPAddress.id}') -AllowFail
        if ($agw) {
            $z = @($agw['zones'] | Where-Object { $_ }); $rows.Add([pscustomobject]@{ Region = $r.n; Component = 'Application Gateway'; Resource = $r.agw; Sku = $agw['sku']; Zones = $(if ($z.Count) { $z -join ',' } else { 'none pinned (zone-redundant by default)' }); SurvivesZoneLoss = (Get-PlatformZoneVerdict $z) })
            if ($agw['pip']) {
                $pip = Invoke-Az @('network', 'public-ip', 'show', '--ids', $agw['pip'], '--query', '{name:name,sku:sku.name,zones:zones}') -AllowFail
                if ($pip) { $pz = @($pip['zones'] | Where-Object { $_ }); $rows.Add([pscustomobject]@{ Region = $r.n; Component = 'App Gateway public IP'; Resource = $pip['name']; Sku = $pip['sku']; Zones = $(if ($pz.Count) { $pz -join ',' } else { 'none pinned (zone-redundant by default)' }); SurvivesZoneLoss = $(if ($pip['sku'] -eq 'Standard') { Get-PlatformZoneVerdict $pz } else { 'no' }) }) }
            }
        }
        $envs = @(Invoke-Az @('containerapp', 'env', 'list', '-g', $r.rg, '--query', '[].{name:name,zr:properties.zoneRedundant}') -AllowFail)
        foreach ($e in $envs) { if ($e) { $rows.Add([pscustomobject]@{ Region = $r.n; Component = 'Container Apps environment'; Resource = $e['name']; Sku = 'Consumption'; Zones = $(if ($e['zr']) { 'zone-redundant' } else { 'none (regional)' }); SurvivesZoneLoss = $(if ($e['zr']) { 'yes' } else { 'no' }) }) } }
        $apim = Invoke-Az @('apim', 'show', '-g', $r.rg, '-n', $r.apim, '--query', '{sku:sku.name,cap:sku.capacity,zones:zones}') -AllowFail
        if ($apim) { $az = @($apim['zones']); $rows.Add([pscustomobject]@{ Region = $r.n; Component = 'API Management'; Resource = $r.apim; Sku = "$($apim['sku']) x$($apim['cap'])"; Zones = (& $fmt $az); SurvivesZoneLoss = $(if ($az.Count -ge 2) { 'yes' } else { 'no' }) }) }
    }
    $vm = Invoke-Az @('vm', 'show', '-g', $Outputs['rg_onprem'], '-n', $Outputs['onprem_vm_name'], '--query', '{loc:location,size:hardwareProfile.vmSize,zones:zones}') -AllowFail
    if ($vm) { $rows.Add([pscustomobject]@{ Region = $vm['loc']; Component = 'Probe VM (simulated on-prem)'; Resource = $Outputs['onprem_vm_name']; Sku = $vm['size']; Zones = (& $fmt @($vm['zones'])); SurvivesZoneLoss = 'no (single VM, test client)' }) }
    return $rows
}

# ------------------------------------------------------- App identity (S10) ----
# The orders-client secret lives in Key Vault; the on-prem client-app probe reads the LATEST
# version every run. Injected versions carry the tag lab-scenario=s10 so reset can find the
# last good version and re-write it (value, expiry, content type, no tags) - which is exactly
# what Terraform (azurerm_key_vault_secret.orders_client) expects, so no drift afterwards.
$script:S10Tag = 'lab-scenario'
$script:S10TagValue = 's10'

function Get-ClientSecretName([hashtable]$Outputs) {
    if ($Outputs['client_secret_kv_name']) { return [string]$Outputs['client_secret_kv_name'] }
    return 'orders-client-secret'
}

# Versions of the client secret, newest first, with an Injected flag.
function Get-ClientSecretVersions([hashtable]$Outputs) {
    $kv = Get-RequiredOutput $Outputs 'key_vault_name'
    $v = @(Invoke-Az @('keyvault', 'secret', 'list-versions', '--vault-name', $kv, '--name', (Get-ClientSecretName $Outputs)))
    return @($v | ForEach-Object {
            $tags = $_['tags']
            [pscustomobject]@{
                Version  = ([string]$_['id']).Split('/')[-1]
                Id       = [string]$_['id']
                Created  = [datetime]$_['attributes']['created']
                Expires  = if ($_['attributes']['expires']) { [datetime]$_['attributes']['expires'] } else { $null }
                Enabled  = [bool]$_['attributes']['enabled']
                Injected = [bool]($tags -and $tags[$script:S10Tag] -eq $script:S10TagValue)
            }
        } | Sort-Object Created -Descending)
}

# Last N client-app probe rows (stage, status, AADSTS error, secret days left).
function Get-ClientAppProbe([hashtable]$Outputs, [int]$Minutes = 15, [int]$Take = 8) {
    $q = @"
ApiProbe_CL
| where TimeGenerated > ago(${Minutes}m) and Target == "client-app"
| top $Take by TimeGenerated desc
| project TimeGenerated, Status, AuthStage, SecretExpiresInDays, ApimRegion, Error = substring(Error, 0, 120)
"@
    return @(Invoke-LawQuery -WorkspaceId (Get-RequiredOutput $Outputs 'law_customer_id') -Query $q -Timespan 'PT2H')
}

# `az ad ...` talks to Microsoft Graph and rejects --subscription, so it bypasses Invoke-Az.
function Invoke-AzAd([string[]]$Arguments, [switch]$AllowFail) {
    $out = & az @Arguments -o json --only-show-errors 2>&1
    if ($LASTEXITCODE -ne 0) {
        if ($AllowFail) { return $null }
        throw "az $($Arguments -join ' ') failed:`n$($out -join "`n")"
    }
    $text = (@($out | ForEach-Object { "$_" }) -join "`n").Trim()
    if (-not $text) { return $null }
    return $text | ConvertFrom-Json -AsHashtable
}
