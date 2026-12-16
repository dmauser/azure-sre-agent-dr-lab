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
function Get-LabOutputs([switch]$Refresh) {
    $o = Get-TfOutputs -Refresh:$Refresh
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


# Fired alerts (Alerts Management) whose rule name starts with $Prefix, in the last $TimeRange.
function Get-FiredAlerts([string]$Prefix = 'dr-lab-', [ValidateSet('1h', '1d', '7d', '30d')][string]$TimeRange = '1h') {
    $sub = Get-LabSubscriptionId
    $r = Invoke-AzRest -Method get -Url "/subscriptions/$sub/providers/Microsoft.AlertsManagement/alerts?api-version=2019-05-05-preview" `
        -UrlParameters @("timeRange=$TimeRange") -AllowFail
    if (-not $r -or -not $r['value']) { return @() }
    return @($r['value'] | Where-Object { $_['name'] -like "$Prefix*" -or ([string]$_['properties']['essentials']['alertRule']) -match "/$([regex]::Escape($Prefix))" } | ForEach-Object {
            $e = $_['properties']['essentials']
            [pscustomobject]@{ Id = ([string]$_['id']).Split('/')[-1]; Name = $_['name']; Severity = $e['severity']; Condition = $e['monitorCondition']; State = $e['alertState']; Fired = $e['startDateTime'] }
        })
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
| summarize Calls = count(), OK = countif(ResponseCode < 400), E5xx = countif(ResponseCode >= 500), T429 = countif(ResponseCode == 429), P95ms = round(percentile(TotalTime, 95), 0) by OperationId
| order by OperationId asc
"@
    return @(Invoke-LawQuery -WorkspaceId (Get-RequiredOutput $Outputs 'law_customer_id') -Query $q -Timespan 'PT2H')
}

function Get-GetOrderPolicyUrl([hashtable]$Outputs) {
    $sub = Get-LabSubscriptionId
    return "/subscriptions/$sub/resourceGroups/$($Outputs['rg_primary'])/providers/Microsoft.ApiManagement/service/$($Outputs['apim_primary_name'])/apis/orders-api/operations/getOrder/policies/policy?api-version=2022-08-01"
}

# Removes every FAULT_* env var from the primary orders-api (and optionally restores APP_VERSION) in ONE update.
function Reset-AcaFaults([hashtable]$Outputs, [string]$App = 'orders-api', [string]$AppVersion) {
    $envs = Invoke-Az @('containerapp', 'show', '-g', $Outputs['rg_primary'], '-n', $App, '--query', 'properties.template.containers[0].env')
    $faults = @($envs | Where-Object { ([string]$_['name']).StartsWith('FAULT_') } | ForEach-Object { [string]$_['name'] })
    $current = @($envs | Where-Object { $_['name'] -eq 'APP_VERSION' } | ForEach-Object { [string]$_['value'] })
    $needVersion = $AppVersion -and ($current -notcontains $AppVersion)
    if (-not $faults.Count -and -not $needVersion) { Write-Ok "Primary $App already at baseline (no FAULT_* vars$(if ($AppVersion) { ", APP_VERSION=$AppVersion" }))"; return }
    $azArgs = @('containerapp', 'update', '-g', $Outputs['rg_primary'], '-n', $App)
    if ($faults.Count) { $azArgs += '--remove-env-vars'; $azArgs += $faults }
    if ($needVersion) { $azArgs += @('--set-env-vars', "APP_VERSION=$AppVersion") }
    Invoke-Az $azArgs | Out-Null
    Write-Ok "Primary $App reset: removed [$($faults -join ', ')]$(if ($needVersion) { "; APP_VERSION -> $AppVersion" })"
}

# Shared verify output for the in-region scenarios (S06-S08).
function Show-InRegionStatus([hashtable]$Outputs, [string]$Id, [string]$Title, [int]$Minutes = 15, [string[]]$EnvNames = @('APP_VERSION')) {
    $app = if ($Outputs['aca_app_name']) { $Outputs['aca_app_name'] } else { 'orders-api' }
    Write-ScenarioBanner -Id $Id -Title $Title -Action 'verify' -Simulates 'In-region incident in East US 2 (ops agent, fix in place).' `
        -Expected 'app-lab-* alert fired for eus2, NO dr-lab-* alert, probes and Front Door stay on East US 2.'
    Write-Step 'Primary orders-api'
    $show = Invoke-Az @('containerapp', 'show', '-g', $Outputs['rg_primary'], '-n', $app)
    $envs = $show['properties']['template']['containers'][0]['env']
    Write-Info "Latest revision: $($show['properties']['latestRevisionName'])"
    foreach ($n in (@($EnvNames) + @($envs | Where-Object { ([string]$_['name']).StartsWith('FAULT_') } | ForEach-Object { $_['name'] }) | Select-Object -Unique)) {
        $v = @($envs | Where-Object { $_['name'] -eq $n } | ForEach-Object { $_['value'] })
        Write-Info ("{0,-18} = {1}" -f $n, $(if ($v.Count) { $v[0] } else { '(not set)' }))
    }
    Write-Step 'Load generator (on-prem VM)'
    Write-Info (Get-VmLoadStatus $Outputs)
    Write-Step "Orders API through apim-eus2 (gateway logs, last $Minutes min)"
    $g = @(Get-OrdersGatewaySummary $Outputs 'primary' $Minutes)
    if ($g.Count) { $g | ForEach-Object { [pscustomobject]$_ } | Format-Table OperationId, Calls, OK, E5xx, T429, P95ms -AutoSize | Out-String -Width 200 | Write-Host }
    else { Write-Warn2 'No gateway-log rows yet (ingestion lag 2-5 min).' }
    Write-Step "ApiProbe_CL (last $Minutes min) - must stay green: this is NOT a regional outage"
    $p = @(Get-ProbeSummary $Outputs $Minutes)
    $p | ForEach-Object { [pscustomobject]$_ } | Format-Table Target, Total, Ok, Failed, ApimRegion -AutoSize | Out-String -Width 200 | Write-Host
    Write-Step 'Fired alerts (last hour)'
    $appAlerts = @(Get-FiredAlerts 'app-lab-')
    $dr = @(Get-FiredAlerts 'dr-lab-')
    if ($appAlerts.Count) { $appAlerts | Format-Table -AutoSize | Out-String -Width 200 | Write-Host; Write-Ok "$($appAlerts.Count) app-lab-* alert(s)" } else { Write-Warn2 'No app-lab-* alert yet (5 min evaluation + ingestion lag).' }
    if ($dr.Count) { $dr | Format-Table -AutoSize | Out-String -Width 200 | Write-Host; Write-Fail "$($dr.Count) dr-lab-* alert(s) fired - this scenario should not trip DR alerts" } else { Write-Ok 'No dr-lab-* alerts (expected)' }
    $st = Get-ScenarioState $Id
    $since = if ($st['injectedAt'] -and -not $st['resetAt']) { ([datetime]$st['injectedAt']).ToUniversalTime() } else { (Get-Date).ToUniversalTime().AddMinutes(-[Math]::Max($Minutes, 180)) }
    Write-Step "Changes made by an SRE agent in $($Outputs['rg_primary']) since $($since.ToString('HH:mm')) UTC (activity log)"
    $w = @(Get-AgentWrites $Outputs $Outputs['rg_primary'] $since)
    if ($w.Count) {
        $w | Format-Table Time, Agent, Operation, Resource -AutoSize | Out-String -Width 200 | Write-Host
        Write-Warn2 "An SRE agent changed the environment (e.g. rolled back the release): that is why the errors stopped. Check its thread for the approval; with no approval it ran unattended - run ./scripts/configure-sre-agent.ps1 to restore the ask policy."
    } else { Write-Ok 'No agent writes - the fault is still in place until someone approves the proposed fix (or you run reset.ps1).' }
    Test-ApprovalGate $Outputs | Out-Null
}

# Is the ops agent gated? Review-mode response plans alone did not pause RunAzCliWriteCommands for the subagent (the S06
# rollback ran with approval = null); configure-sre-agent.ps1 sets a global 'ask' tool access policy that does.
function Test-ApprovalGate([hashtable]$Outputs, [string]$AgentKey = 'ops') {
    $ep = $Outputs["sre_${AgentKey}_agent_endpoint"]; $name = $Outputs["sre_${AgentKey}_agent_name"]
    if (-not $ep) { return $true }
    try { $perm = (Invoke-SreApi -Method Get -Endpoint $ep -Path '/api/v2/agent/settings/global').permissions }
    catch { Write-Warn2 "Could not read the tool access policy of ${name}: $_"; return $false }
    $gated = ('RunAzCliWriteCommands' -in @($perm.ask)) -and -not (@($perm.allow) | Where-Object { 'RunAzCliWriteCommands' -like $_ })
    if ($gated) { Write-Ok "Approval gate on: $name proposes the fix and waits for Approve (Review mode + 'ask' on RunAzCliWriteCommands)." }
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
