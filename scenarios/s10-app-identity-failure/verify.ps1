#Requires -Version 7.2
<#
.SYNOPSIS
  S10 verify - client-app probe (fresh token every run), Entra credential + Key Vault version
  history, managed-identity probes (must stay green in BOTH regions), alerts (app-lab-client-*
  yes, dr-lab-* no).
#>
[CmdletBinding()]
param([int]$Minutes = 15)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs -Refresh
$kv = Get-RequiredOutput $o 'key_vault_name'
$name = Get-ClientSecretName $o
$appId = Get-RequiredOutput $o 'client_app_id'
$st = Get-ScenarioState 'S10'
Write-ScenarioBanner -Id 'S10' -Title 'App registration failure (global identity)' -Action 'verify' `
    -Simulates $(if ($st['mode']) { "Injected mode: $($st['mode']) at $($st['injectedAt'])" } else { 'No active injection recorded (baseline).' }) `
    -Expected 'client-app probe failing at AuthStage=token (or SecretExpiresInDays <= 14); internal/internet probes green; app-lab-client-* alert; no dr-lab-* alert.'

Write-Step "Client-app probe (Target=client-app, last $Minutes min)"
$c = @(Get-ClientAppProbe $o $Minutes)
if ($c.Count) {
    $c | ForEach-Object { [pscustomobject]$_ } | Format-Table TimeGenerated, Status, AuthStage, SecretExpiresInDays, ApimRegion, Error -AutoSize -Wrap | Out-String -Width 220 | Write-Host
    $last = $c[0]
    if ($last['AuthStage'] -eq 'ok') { Write-Ok "Latest run OK (secret expires in $($last['SecretExpiresInDays']) days)" }
    else { Write-Warn2 "Latest run failed at stage '$($last['AuthStage'])'" }
} else { Write-Warn2 'No client-app rows yet (probe runs every 30 s; ingestion lag 2-5 min).' }

Write-Step "Entra app registration $appId (password credentials)"
$creds = @(Invoke-AzAd @('ad', 'app', 'credential', 'list', '--id', $appId) -AllowFail)
if ($creds.Count) { $creds | ForEach-Object { [pscustomobject]@{ DisplayName = $_['displayName']; KeyId = $_['keyId']; Hint = $_['hint']; Expires = $_['endDateTime'] } } | Format-Table -AutoSize | Out-String -Width 200 | Write-Host }
else { Write-Warn2 'No password credential on the app registration (CredentialRevoked) - or no Graph rights to list it.' }

Write-Step "Key Vault $kv/$name (newest first)"
Get-ClientSecretVersions $o | Select-Object -First 5 | Format-Table Version, Created, Expires, Enabled, Injected -AutoSize | Out-String -Width 200 | Write-Host

Write-Step "Managed-identity probes (last $Minutes min) - must stay green: identity is global, NOT a regional outage"
@(Get-ProbeSummary $o $Minutes) | ForEach-Object { [pscustomobject]$_ } | Where-Object Target -ne 'client-app' | Format-Table Target, Total, Ok, Failed, ApimRegion -AutoSize | Out-String -Width 200 | Write-Host

Write-Step 'Fired alerts (last hour)'
$appAlerts = @(Get-FiredAlerts 'app-lab-client-')
$dr = @(Get-FiredAlerts 'dr-lab-')
if ($appAlerts.Count) { $appAlerts | Format-Table -AutoSize | Out-String -Width 200 | Write-Host; Write-Ok "$($appAlerts.Count) app-lab-client-* alert(s)" } else { Write-Warn2 'No app-lab-client-* alert yet (evaluation window + ingestion lag).' }
if ($dr.Count) { $dr | Format-Table -AutoSize | Out-String -Width 200 | Write-Host; Write-Fail "$($dr.Count) dr-lab-* alert(s) - an identity failure must NOT trip DR alerts" } else { Write-Ok 'No dr-lab-* alerts (expected: failing over would not fix identity)' }
