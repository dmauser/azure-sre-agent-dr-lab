#Requires -Version 7.2
<#
.SYNOPSIS
  S10 inject - application identity failure: the orders-client APP REGISTRATION stops working
  (or is about to). Identity is tenant-global, so this is NOT a regional problem and failover
  cannot help: both regional API Management gateways validate the same Entra tokens.

.PARAMETER Mode
  BadRotation       (default) A "rotation" writes a wrong secret as the new Key Vault version.
                    Entra rejects it: AADSTS7000215 (invalid client secret). Controller-safe
                    (Key Vault only), reset re-writes the last good version.
  CredentialRevoked The client secret is deleted from the app registration in Entra ID (what an
                    expired or revoked credential looks like). The vault still holds the old
                    value. Needs Microsoft Graph rights (app owner); reset runs a targeted
                    terraform apply that issues a new credential and stores it in Key Vault.
  Expiring          Proactive: the vault secret now expires in -Days days (default 5). Calls
                    keep working; app-lab-client-secret-expiring (Sev3) asks for a rotation.
#>
[CmdletBinding()]
param(
    [ValidateSet('BadRotation', 'CredentialRevoked', 'Expiring')][string]$Mode = 'BadRotation',
    [ValidateRange(1, 14)][int]$Days = 5,
    [switch]$WhatIf
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs -Require key_vault_name, client_app_id, client_secret_kv_name
$kv = Get-RequiredOutput $o 'key_vault_name'
$name = Get-ClientSecretName $o
$appId = Get-RequiredOutput $o 'client_app_id'

$expected = switch ($Mode) {
    'Expiring' { "app-lab-client-secret-expiring (Sev3) in ~5-15 min -> sre-ops-eus2 reads the vault metadata (expiry), confirms calls still succeed and proposes a rotation plan. No failover." }
    default { "app-lab-client-auth-failures (Sev2) in ~3-6 min -> sre-ops-eus2 sees AuthStage=token + the AADSTS code in ApiProbe_CL, sees the managed-identity probes green in BOTH regions (so not regional), correlates with the Key Vault version history / app credential, and proposes the fix. No dr-lab-* alert, no failover." }
}
Write-ScenarioBanner -Id 'S10' -Title "App registration failure - $Mode (global identity)" -Action 'inject' `
    -Simulates $(switch ($Mode) {
        'BadRotation' { "A secret rotation wrote a wrong value to Key Vault ($kv/$name). The orders-client app can no longer get tokens." }
        'CredentialRevoked' { "The orders-client secret was deleted/expired in Entra ID (app $appId). Key Vault still holds the dead secret." }
        'Expiring' { "The orders-client secret expires in $Days days and nobody rotated it yet." }
    }) -Expected $expected

$versions = @(Get-ClientSecretVersions $o)
$good = @($versions | Where-Object { -not $_.Injected -and $_.Enabled } | Select-Object -First 1)
if (-not $good.Count) { throw "No good (untagged) version of $name in $kv - run reset.ps1 (or terraform apply) first." }
$st = @{ mode = $Mode; goodVersion = $good[0].Version; injectedAt = (Get-Date).ToUniversalTime().ToString('o') }
if (-not $WhatIf) { Test-AlertRearmed $(if ($Mode -eq 'Expiring') { 'app-lab-client-secret-expiring' } else { 'app-lab-client-auth-failures' }) | Out-Null }

switch ($Mode) {
    'BadRotation' {
        $bad = 'S10~' + -join ((1..36) | ForEach-Object { [char](Get-Random -InputObject ([int[]](48..57 + 65..90 + 97..122))) })
        $exp = if ($good[0].Expires) { $good[0].Expires.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') } else { $null }
        if ($WhatIf) { Write-Info "WhatIf: az keyvault secret set --vault-name $kv --name $name --value <random> --tags $($script:S10Tag)=$($script:S10TagValue)"; return }
        $a = @('keyvault', 'secret', 'set', '--vault-name', $kv, '--name', $name, '--value', $bad, '--content-type', "entra-client-secret;appId=$appId", '--tags', "$($script:S10Tag)=$($script:S10TagValue)", '--output', 'none')
        if ($exp) { $a += @('--expires', $exp) }
        Invoke-Az $a | Out-Null
        Write-Ok "New version of $name written with a WRONG value (tagged $($script:S10Tag)=$($script:S10TagValue)); last good version $($good[0].Version)"
    }
    'Expiring' {
        $exp = (Get-Date).ToUniversalTime().AddDays($Days).ToString('yyyy-MM-ddTHH:mm:ssZ')
        if ($WhatIf) { Write-Info "WhatIf: re-write the current value of $name with --expires $exp"; return }
        $value = [string](Invoke-Az @('keyvault', 'secret', 'show', '--id', $good[0].Id, '--query', 'value', '-o', 'json'))
        Invoke-Az @('keyvault', 'secret', 'set', '--vault-name', $kv, '--name', $name, '--value', $value, '--content-type', "entra-client-secret;appId=$appId", '--expires', $exp, '--tags', "$($script:S10Tag)=$($script:S10TagValue)", '--output', 'none') | Out-Null
        Write-Ok "$name now expires $exp (same value, new version tagged $($script:S10Tag)=$($script:S10TagValue))"
    }
    'CredentialRevoked' {
        $creds = @(Invoke-AzAd @('ad', 'app', 'credential', 'list', '--id', $appId) | Where-Object { $_ })
        $lab = @($creds | Where-Object { $_['displayName'] -eq 'lab-client-credentials' })
        if (-not $lab.Count) { throw "No 'lab-client-credentials' secret on app $appId (already revoked? run reset.ps1)." }
        if ($WhatIf) { Write-Info "WhatIf: az ad app credential delete --id $appId --key-id $($lab[0]['keyId'])"; return }
        Invoke-AzAd @('ad', 'app', 'credential', 'delete', '--id', $appId, '--key-id', [string]$lab[0]['keyId']) | Out-Null
        $st['revokedKeyId'] = [string]$lab[0]['keyId']
        Write-Ok "Deleted credential $($lab[0]['keyId']) ('lab-client-credentials') from app registration $appId"
        Write-Info 'Entra can take 1-3 minutes to stop accepting the deleted secret.'
    }
}
Set-ScenarioState 'S10' $st
Write-Info 'Managed-identity probes (internal/internet) are unaffected: they use the VM identity, not this app registration.'
Write-Info 'Watch: .\verify.ps1   Undo: .\reset.ps1'
