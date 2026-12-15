#Requires -Version 7.2
<#
.SYNOPSIS
  Deploys the Azure SRE Agent regional failover (DR) lab with Terraform.

.DESCRIPTION
  1. Checks prerequisites (Azure CLI, Terraform >= 1.9) and resolves the tenant of the target subscription.
  2. Registers the resource providers the lab needs.
  3. Writes infra\terraform\terraform.auto.tfvars.json (subscription, tenant, prefix, feature flags).
  4. Runs terraform init + apply (ARM_SUBSCRIPTION_ID / ARM_TENANT_ID set for this process only).
  5. Caches the Terraform outputs in .lab-state.json (sensitive outputs are never written to disk).
  6. Configures both Azure SRE Agents (scripts\configure-sre-agent.ps1) when they were deployed.
  7. Builds the Scenario Controller image in ACR and rolls it out (scripts\deploy-controller.ps1) unless -SkipController.

  API Management in internal VNet mode takes 45-90 minutes per instance (both regions deploy in parallel).
  Re-runnable: terraform apply is idempotent.

.PARAMETER SubscriptionId
  Target subscription. Every az call passes it explicitly (your default az context may differ).
.PARAMETER Prefix
  Resource name prefix (rg-<prefix>-global, apim-<prefix>-eus2-<suffix>, ...).
.PARAMETER SkipSreAgents
  Do not deploy the two Azure SRE Agents (deploy_sre_agents = false).
.PARAMETER SkipChaos
  Do not deploy the Chaos Studio experiment (S01 then uses the script fallback).
.PARAMETER SkipInternet
  Do not deploy Front Door + Application Gateways (internet path).
.PARAMETER SkipController
  Do not deploy the Scenario Controller web console (deploy_controller = false).
.PARAMETER AutoApprove
  Pass -auto-approve to terraform apply.

.EXAMPLE
  ./scripts/deploy.ps1 -AutoApprove
.EXAMPLE
  ./scripts/deploy.ps1 -SkipSreAgents -SkipChaos
#>
[CmdletBinding()]
param(
    [string]$SubscriptionId,
    [ValidatePattern('^[a-z][a-z0-9]{1,9}$')][string]$Prefix = 'drlab',
    [ValidateSet('ReadOnly', 'Review', 'Autonomous')][string]$SreAgentMode = 'Review',
    [switch]$SkipSreAgents,
    [switch]$SkipChaos,
    [switch]$SkipInternet,
    [switch]$SkipController,
    [switch]$SkipSreAgentConfig,
    [switch]$AutoApprove
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\common.ps1"
if (-not $SubscriptionId) { $SubscriptionId = Get-LabSubscriptionId }
Set-LabSubscription $SubscriptionId
$started = Get-Date

# --- 0. Prerequisites ------------------------------------------------------------------------------
Write-Step 'Checking prerequisites'
if (-not (Get-Command az -ErrorAction SilentlyContinue)) { throw 'Azure CLI (az) not found. Install https://aka.ms/azcli' }
$tfCmd = Get-Command terraform -ErrorAction SilentlyContinue
if (-not $tfCmd) { throw 'Terraform not found. Install Terraform >= 1.9 (https://developer.hashicorp.com/terraform/install)' }
$tfVersion = [version]((& terraform version -json | ConvertFrom-Json).terraform_version -replace '-.*$', '')
if ($tfVersion -lt [version]'1.9.0') { throw "Terraform $tfVersion found; >= 1.9 is required." }
Write-Ok "az $((& az version -o json | ConvertFrom-Json).'azure-cli'), terraform $tfVersion"

$account = Invoke-Az @('account', 'show', '--subscription', $SubscriptionId) -AllowFail
if (-not $account) { throw "Cannot read subscription $SubscriptionId. Run: az login --tenant <tenant-of-$SubscriptionId>`n$script:LastAzError" }
$tenantId = $account.tenantId
Write-Ok "$($account.name) ($SubscriptionId) tenant $tenantId as $($account.user.name)"

# --- 1. Resource providers -----------------------------------------------------------------------
Write-Step 'Registering resource providers'
$providers = 'Microsoft.App', 'Microsoft.ApiManagement', 'Microsoft.Network', 'Microsoft.Cdn', 'Microsoft.KeyVault',
'Microsoft.OperationalInsights', 'Microsoft.Insights', 'Microsoft.Chaos', 'Microsoft.AlertsManagement', 'Microsoft.ContainerService'
foreach ($ns in $providers) {
    $st = Invoke-Az @('provider', 'show', '--namespace', $ns, '--query', 'registrationState', '-o', 'tsv') -Raw -AllowFail
    if ($st -eq 'Registered') { Write-Ok "$ns Registered"; continue }
    Invoke-Az @('provider', 'register', '--namespace', $ns) -Raw | Out-Null
    Write-Ok "$ns registering (was '$st')"
}

# --- 2. Terraform variables ----------------------------------------------------------------------
Write-Step 'Writing infra\terraform\terraform.auto.tfvars.json'
$tfvarsPath = Join-Path $script:TfDir 'terraform.auto.tfvars.json'
$tfvars = [ordered]@{}
if (Test-Path $tfvarsPath) {
    # Keep any extra variables the user added by hand; ours win.
    $existing = Get-Content $tfvarsPath -Raw | ConvertFrom-Json -AsHashtable
    foreach ($k in $existing.Keys) { $tfvars[$k] = $existing[$k] }
}
$tfvars['subscription_id'] = $SubscriptionId
$tfvars['tenant_id'] = $tenantId
$tfvars['prefix'] = $Prefix
$tfvars['deploy_sre_agents'] = (-not $SkipSreAgents)
$tfvars['sre_agent_mode'] = $SreAgentMode
$tfvars['deploy_chaos'] = (-not $SkipChaos)
$tfvars['deploy_internet_ingress'] = (-not $SkipInternet)
$tfvars['deploy_controller'] = (-not $SkipController)
$tfvars | ConvertTo-Json -Depth 5 | Set-Content -Path $tfvarsPath -Encoding utf8NoBOM
Write-Ok (($tfvars.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', ')

$state = Get-LabState
$state.subscriptionId = $SubscriptionId
$state.tenantId = $tenantId
$state.prefix = $Prefix
$state.deployFlags = @{ sreAgents = (-not $SkipSreAgents); chaos = (-not $SkipChaos); internet = (-not $SkipInternet); controller = (-not $SkipController); sreAgentMode = $SreAgentMode }
Save-LabState $state

# --- 3. Terraform init + apply -------------------------------------------------------------------
$env:ARM_SUBSCRIPTION_ID = $SubscriptionId
$env:ARM_TENANT_ID = $tenantId
Write-Step 'terraform init'
& terraform "-chdir=$script:TfDir" init -input=false -upgrade
if ($LASTEXITCODE) { throw 'terraform init failed' }

Write-Step 'terraform apply'
Write-Warn2 'API Management (internal VNet mode) takes 45-90 minutes per instance; both regions deploy in parallel. Keep this window open.'
$applyArgs = @("-chdir=$script:TfDir", 'apply', '-input=false')
if ($AutoApprove) { $applyArgs += '-auto-approve' }
& terraform @applyArgs
if ($LASTEXITCODE) { throw 'terraform apply failed (re-run ./scripts/deploy.ps1; apply is idempotent)' }

# --- 4. Outputs -------------------------------------------------------------------------------------
Write-Step 'Caching Terraform outputs in .lab-state.json'
$o = Get-TfOutputs -Refresh
$state = Get-LabState
$state.deployedAt = (Get-Date).ToUniversalTime().ToString('o')
Save-LabState $state
Write-Ok "Primary APIM $($o['apim_primary_name']) ($($o['apim_primary_private_ip'])), DR APIM $($o['apim_dr_name']) ($($o['apim_dr_private_ip']))"
if ($o['frontdoor_endpoint_hostname']) { Write-Ok "Front Door https://$($o['frontdoor_endpoint_hostname'])/orders-api/orders" }

# --- 5. SRE Agents data plane ------------------------------------------------------------------
$agentsDeployed = [bool]($o['sre_dr_agent_name'] -or $o['sre_ops_agent_name'])
if ($agentsDeployed -and -not $SkipSreAgentConfig) {
    $configure = Join-Path $PSScriptRoot 'configure-sre-agent.ps1'
    if (Test-Path $configure) {
        Write-Step 'Configuring the Azure SRE Agents (data plane)'
        # Pass only the parameters the configure script declares (it is maintained separately).
        $declared = (Get-Command $configure).Parameters
        $cfgArgs = @{}
        if ($declared.ContainsKey('SubscriptionId')) { $cfgArgs.SubscriptionId = $SubscriptionId }
        if ($declared.ContainsKey('SkipIfMissing')) { $cfgArgs.SkipIfMissing = $true }
        & $configure @cfgArgs
    } else {
        Write-Warn2 'scripts\configure-sre-agent.ps1 not found; skipping SRE Agent data-plane configuration.'
    }
} elseif (-not $agentsDeployed) { Write-Warn2 'SRE Agents not deployed (-SkipSreAgents); skipping agent configuration.' }

# --- 6. Scenario Controller image ----------------------------------------------------------------
# Terraform created the app on a placeholder image; build the console and roll it out.
if ($o['controller_app_name']) {
    & (Join-Path $PSScriptRoot 'deploy-controller.ps1') -SubscriptionId $SubscriptionId
}

Write-Step "Done in $([int]((Get-Date) - $started).TotalMinutes) min"
Write-Host "  Internal API : https://$($o['api_hostname'])/orders-api/orders (from the on-prem VM)"
if ($o['frontdoor_endpoint_hostname']) { Write-Host "  Internet API : https://$($o['frontdoor_endpoint_hostname'])/orders-api/orders" }
if ($agentsDeployed) { Write-Host "  SRE Agents   : https://sre.azure.com  ($($o['sre_ops_agent_name']), $($o['sre_dr_agent_name']))" }
if ($o['workbook_url']) { Write-Host "  Workbook     : $($o['workbook_url'])" }
if ($o['controller_url']) { Write-Host "  Controller   : $($o['controller_url'])  (Scenario Controller, Entra sign-in)" }
Write-Host '  Next         : ./scripts/validate.ps1   then   ./scripts/call-api.ps1 -Path both'
