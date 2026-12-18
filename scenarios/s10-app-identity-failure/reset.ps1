#Requires -Version 7.2
<#
.SYNOPSIS
  S10 reset - restores a working orders-client credential, whatever mode was injected.

  1. If the 'lab-client-credentials' secret is missing from the app registration (CredentialRevoked),
     a targeted `terraform apply` re-creates it and stores the new value in Key Vault.
  2. Otherwise, if the newest Key Vault version is an injected one (tag lab-scenario=s10), the last
     good version (value, expiry, content type, no tags) is written back as the newest version.
  Either way Terraform sees no drift afterwards.
#>
[CmdletBinding()]
param([switch]$KeepAlerts, [switch]$WhatIf)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs -Require key_vault_name, client_app_id, client_secret_kv_name
$kv = Get-RequiredOutput $o 'key_vault_name'
$name = Get-ClientSecretName $o
$appId = Get-RequiredOutput $o 'client_app_id'
Write-ScenarioBanner -Id 'S10' -Title 'App registration failure (global identity)' -Action 'reset' `
    -Simulates 'Roll back the bad secret / re-issue the revoked credential.' `
    -Expected 'client-app probe back to AuthStage=ok within ~2 minutes; app-lab-client-* alerts resolve.'

Write-Step 'Entra app registration credential'
$creds = @(Invoke-AzAd @('ad', 'app', 'credential', 'list', '--id', $appId) | Where-Object { $_ })
$lab = @($creds | Where-Object { $_['displayName'] -eq 'lab-client-credentials' })
if (-not $lab.Count) {
    Write-Warn2 "App $appId has no 'lab-client-credentials' secret - re-issuing it with a targeted terraform apply"
    if ($WhatIf) { Write-Info "WhatIf: terraform apply -target=azuread_application_password.client -target=azurerm_key_vault_secret.orders_client"; return }
    $env:ARM_SUBSCRIPTION_ID = Get-RequiredOutput $o 'subscription_id'
    $env:ARM_TENANT_ID = Get-RequiredOutput $o 'tenant_id'
    & terraform "-chdir=$script:TfDir" apply -input=false -auto-approve -compact-warnings '-target=azuread_application_password.client' '-target=azurerm_key_vault_secret.orders_client' 2>&1 | Select-String -Pattern '^(Apply complete|Error|.*(created|destroyed|modified))' | ForEach-Object { Write-Info $_.Line }
    if ($LASTEXITCODE) { throw 'targeted terraform apply failed - re-run reset.ps1' }
    $null = Get-LabOutputs -Refresh
    Write-Ok 'New credential issued in Entra ID and stored as the latest Key Vault version'
} else {
    Write-Ok "Credential $($lab[0]['keyId']) present (expires $($lab[0]['endDateTime']))"
}

Write-Step "Key Vault $kv/$name"
$versions = @(Get-ClientSecretVersions $o)
if (-not $versions.Count) { throw "No versions of $name in $kv" }
if ($versions[0].Injected) {
    $good = @($versions | Where-Object { -not $_.Injected -and $_.Enabled } | Select-Object -First 1)
    if (-not $good.Count) { throw "No untagged version of $name to roll back to - run terraform apply -target=azurerm_key_vault_secret.orders_client" }
    if ($WhatIf) { Write-Info "WhatIf: re-write version $($good[0].Version) as the newest version"; return }
    $g = Invoke-Az @('keyvault', 'secret', 'show', '--id', $good[0].Id)
    $a = @('keyvault', 'secret', 'set', '--vault-name', $kv, '--name', $name, '--value', [string]$g['value'], '--output', 'none')
    if ($g['contentType']) { $a += @('--content-type', [string]$g['contentType']) }
    if ($g['attributes']['expires']) { $a += @('--expires', ([datetime]$g['attributes']['expires']).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')) }
    Invoke-Az $a | Out-Null
    Write-Ok "Rolled back: last good version $($good[0].Version) re-written as the newest (untagged) version"
} else {
    Write-Ok "Newest version $($versions[0].Version) is not an injected one (expires $($versions[0].Expires))"
}

if (-not $KeepAlerts) { Close-LabAlerts 'app-lab-client-' }  # alertState stays Acknowledged otherwise (see TROUBLESHOOTING)
Set-ScenarioState 'S10' @{ resetAt = (Get-Date).ToUniversalTime().ToString('o') }
Write-Info 'The client-app probe reads the newest version on every run; expect AuthStage=ok within ~2 minutes (.\verify.ps1).'
