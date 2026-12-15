#Requires -Version 7.2
<#
.SYNOPSIS
  Destroys the DR lab (terraform destroy) and purges soft-deleted Key Vault / APIM instances.

.DESCRIPTION
  - Asks for confirmation unless -Force.
  - Runs `terraform destroy` in infra/terraform (ARM_SUBSCRIPTION_ID / ARM_TENANT_ID are set).
  - If there is no Terraform state (or -UseAzFallback is set, or destroy fails), deletes the resource groups
    rg-<prefix>-global, rg-<prefix>-primary-eus2, rg-<prefix>-dr-cus, rg-<prefix>-onprem, rg-<prefix>-control-cus
    (Scenario Controller) plus the two Container Apps infrastructure groups with `az group delete --no-wait`,
    and removes the controller's Entra sign-in app registration and custom role (not inside any group).
  - Purges soft-deleted Key Vaults and APIM services whose names start with the prefix (unless -SkipPurge).
  - Removes the cached outputs from .lab-state.json.

.EXAMPLE
  ./scripts/destroy-lab.ps1
.EXAMPLE
  ./scripts/destroy-lab.ps1 -Force -UseAzFallback
#>
[CmdletBinding()]
param(
    [string]$SubscriptionId,
    [string]$Prefix,
    [switch]$Force,
    [switch]$UseAzFallback,
    [switch]$SkipPurge
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\common.ps1"
$repoRoot = Split-Path $PSScriptRoot -Parent
$tfDir = Join-Path $repoRoot 'infra\terraform'
$state = Get-LabState
$tfvarsPath = Join-Path $tfDir 'terraform.auto.tfvars.json'
$tfvars = if (Test-Path $tfvarsPath) { Get-Content $tfvarsPath -Raw | ConvertFrom-Json -AsHashtable } else { @{} }

if (-not $SubscriptionId) { $SubscriptionId = if ($tfvars['subscription_id']) { $tfvars['subscription_id'] } else { Get-LabSubscriptionId } }
if (-not $Prefix) { $Prefix = if ($tfvars['prefix']) { $tfvars['prefix'] } else { 'drlab' } }
Set-LabSubscription $SubscriptionId
$tenantId = if ($tfvars['tenant_id']) { $tfvars['tenant_id'] } elseif ($state['tenantId']) { $state['tenantId'] } else {
    Invoke-Az @('account', 'show', '--query', 'tenantId', '-o', 'tsv') -Raw
}

$groups = @("rg-$Prefix-global", "rg-$Prefix-primary-eus2", "rg-$Prefix-dr-cus", "rg-$Prefix-onprem", "rg-$Prefix-control-cus",
    "rg-$Prefix-primary-eus2-aca-infra", "rg-$Prefix-dr-cus-aca-infra")

Write-Step "Destroy DR lab '$Prefix' in subscription $SubscriptionId"
$groups | ForEach-Object { Write-Info "  $_" }
if (-not $Force) {
    $answer = Read-Host "Type the prefix '$Prefix' to confirm deletion"
    if ($answer -ne $Prefix) { Write-Warn2 'Aborted.'; return }
}

$hasState = (Test-Path (Join-Path $tfDir 'terraform.tfstate')) -or (Test-Path (Join-Path $tfDir '.terraform'))
$tfOk = $false
if (-not $UseAzFallback -and $hasState -and (Get-Command terraform -ErrorAction SilentlyContinue)) {
    Write-Step 'terraform destroy'
    $env:ARM_SUBSCRIPTION_ID = $SubscriptionId
    $env:ARM_TENANT_ID = $tenantId
    & terraform "-chdir=$tfDir" destroy -auto-approve -input=false
    $tfOk = ($LASTEXITCODE -eq 0)
    if ($tfOk) { Write-Ok 'terraform destroy completed' } else { Write-Warn2 'terraform destroy failed; falling back to az group delete' }
} else { Write-Warn2 'No Terraform state (or -UseAzFallback): deleting resource groups with az' }

if (-not $tfOk) {
    Write-Step 'az group delete'
    foreach ($rg in $groups) {
        if ((Invoke-Az @('group', 'exists', '-n', $rg) -Raw) -ne 'true') { Write-Info "$rg does not exist"; continue }
        Invoke-Az @('group', 'delete', '-n', $rg, '--yes', '--no-wait') -Raw | Out-Null
        Write-Ok "$rg deletion started"
    }
    # Scenario Controller objects that live outside the resource groups.
    # 'az ad' does not accept --subscription, so call Microsoft Graph with a token for the lab tenant.
    try {
    $graph = @{ Authorization = "Bearer $(Get-AzAccessToken 'https://graph.microsoft.com')" }
    $filter = [uri]::EscapeDataString("startswith(displayName,'$Prefix-scenario-controller-')")
    $apps = @((Invoke-RestMethod -Headers $graph -Uri "https://graph.microsoft.com/v1.0/applications?`$filter=$filter&`$select=id,displayName").value)
    foreach ($a in $apps) {
        Invoke-RestMethod -Method Delete -Headers $graph -Uri "https://graph.microsoft.com/v1.0/applications/$($a.id)" | Out-Null
        Write-Ok "Deleted app registration $($a.displayName)"
    }
    } catch { Write-Warn2 "Could not remove the controller app registration: $($_.Exception.Message)" }
    $roles = @(Invoke-Az @('role', 'definition', 'list', '--custom-role-only', 'true', '--query', "[?starts_with(roleName, '$Prefix-scenario-controller-')].{name:roleName,id:id}") -AllowFail)
    foreach ($role in $roles | Where-Object { $_ }) {
        # A custom role can only be deleted once its assignments are gone (RG deletion is asynchronous).
        $ids = @("$(Invoke-Az @('role', 'assignment', 'list', '--all', '--query', "[?roleDefinitionId=='$($role.id)'].id", '-o', 'tsv') -Raw -AllowFail)" -split '\r?\n' | Where-Object { $_ })
        foreach ($id in $ids) { Invoke-Az @('role', 'assignment', 'delete', '--ids', $id) -Raw -AllowFail | Out-Null }
        Invoke-Az @('role', 'definition', 'delete', '--name', $role.name, '--scope', "/subscriptions/$SubscriptionId/resourceGroups/rg-$Prefix-global") -Raw -AllowFail | Out-Null
        Write-Ok "Deleted custom role $($role.name)"
    }
    Write-Warn2 'Deletion runs in the background (APIM takes 15-30 min). Re-run with -Force to purge soft-deleted resources afterwards.'
}

if (-not $SkipPurge) {
    Write-Step 'Purge soft-deleted Key Vaults / APIM'
    $kvs = @(Invoke-Az @('keyvault', 'list-deleted', '--resource-type', 'vault', '--query', "[?starts_with(name, '$Prefix')].{name:name,location:properties.location}") -AllowFail)
    foreach ($kv in $kvs | Where-Object { $_ }) {
        Invoke-Az @('keyvault', 'purge', '-n', $kv.name, '--location', $kv.location) -Raw -AllowFail | Out-Null
        Write-Ok "Purged Key Vault $($kv.name)"
    }
    $apims = @(Invoke-Az @('apim', 'deletedservice', 'list', '--query', "[?starts_with(name, '$Prefix')].{name:name,location:location}") -AllowFail)
    foreach ($a in $apims | Where-Object { $_ }) {
        Invoke-Az @('apim', 'deletedservice', 'purge', '--service-name', $a.name, '--location', $a.location) -Raw -AllowFail | Out-Null
        Write-Ok "Purged APIM $($a.name)"
    }
    if (-not $kvs.Count -and -not $apims.Count) { Write-Info 'Nothing to purge (yet).' }
}

$state = Get-LabState
foreach ($k in 'tf', 'scenarios', 'lastFailover', 'lastFailback') { if ($state.ContainsKey($k)) { $state.Remove($k) } }
Save-LabState $state
Write-Ok 'Done.'
