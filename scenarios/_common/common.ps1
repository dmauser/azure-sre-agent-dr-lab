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
            [pscustomobject]@{ Name = $_['name']; Severity = $e['severity']; Condition = $e['monitorCondition']; State = $e['alertState']; Fired = $e['startDateTime'] }
        })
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
