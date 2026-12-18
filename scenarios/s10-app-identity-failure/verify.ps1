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
$o = Get-LabOutputs -Require key_vault_name, client_app_id, client_secret_kv_name
$kv = Get-RequiredOutput $o 'key_vault_name'
$name = Get-ClientSecretName $o
$appId = Get-RequiredOutput $o 'client_app_id'
$st = Get-ScenarioState 'S10'
Write-ScenarioBanner -Id 'S10' -Title 'App registration failure (global identity)' -Action 'verify' `
    -Simulates $(if ($st['mode']) { "Injected mode: $($st['mode']) at $($st['injectedAt'])" } else { 'No active injection recorded (baseline).' }) `
    -Expected $(if ($st['mode'] -eq 'Expiring') { 'client-app probe still OK but SecretExpiresInDays <= 14; internal/internet probes green; app-lab-client-secret-expiring alert; no dr-lab-* alert.' } else { 'client-app probe failing at AuthStage=token (AADSTS code); internal/internet probes green; app-lab-client-auth-failures alert; no dr-lab-* alert.' })

Write-Step "Client-app probe (Target=client-app, last $Minutes min)"
$c = @(Get-ClientAppProbe $o $Minutes)
if ($c.Count) {
    $c | ForEach-Object { [pscustomobject]$_ } | Format-Table TimeGenerated, Status, AuthStage, SecretExpiresInDays, ApimRegion, Error -AutoSize -Wrap | Out-String -Width 220 | Write-Host
    $last = $c[0]
    if ($last['AuthStage'] -eq 'ok') { Write-Ok "Latest run OK (secret expires in $($last['SecretExpiresInDays']) days)" }
    else { Write-Warn2 "Latest run failed at stage '$($last['AuthStage'])'" }
} else { Write-Warn2 'No client-app rows yet (probe runs every 30 s; ingestion lag 2-5 min).' }

Write-Step "Entra app registration $appId (password credentials)"
$creds = @(Invoke-AzAd @('ad', 'app', 'credential', 'list', '--id', $appId) -AllowFail | Where-Object { $_ })
if ($creds.Count) { $creds | ForEach-Object { [pscustomobject]@{ DisplayName = $_['displayName']; KeyId = $_['keyId']; Hint = $_['hint']; Expires = Format-LabUtc $_['endDateTime'] } } | Format-Table -AutoSize | Out-String -Width 200 | Write-Host }
else { Write-Warn2 'No password credential on the app registration (CredentialRevoked) - or no Graph rights to list it.' }

Write-Step "Key Vault $kv/$name (newest first)"
Get-ClientSecretVersions $o | Select-Object -First 5 | Format-Table Version, @{ n = 'Created (UTC)'; e = { Format-LabUtc $_.Created } }, @{ n = 'Expires (UTC)'; e = { Format-LabUtc $_.Expires } }, Enabled, Injected -AutoSize | Out-String -Width 200 | Write-Host

Write-Step "Managed-identity probes (last $Minutes min) - must stay green: identity is global, NOT a regional outage"
@(Get-ProbeSummary $o $Minutes) | ForEach-Object { [pscustomobject]$_ } | Where-Object Target -ne 'client-app' | Format-Table Target, Total, Ok, Failed, ApimRegion -AutoSize | Out-String -Width 200 | Write-Host

Write-Step 'Alerts (last day): app-lab-client-* and dr-lab-*'
$all = @(Get-LabAlerts '1d')
$appAlerts = @(Get-FiredAlerts 'app-lab-client-' -From $all)
$injectedAt = if ($st['injectedAt'] -and -not $st['resetAt']) { ([datetime]$st['injectedAt']).ToUniversalTime() } else { $null }
# Each mode trips its own rule: Expiring -> secret-expiring, BadRotation/CredentialRevoked -> auth-failures.
$rule = if ($st['mode'] -eq 'Expiring') { 'app-lab-client-secret-expiring' } else { 'app-lab-client-auth-failures' }
$current = @($appAlerts | Where-Object { $_.Name -like "$rule*" -and $_.Condition -eq 'Fired' -and $injectedAt -and ([datetime]$_.Fired).ToUniversalTime() -ge $injectedAt.AddMinutes(-1) })
$stale = @($appAlerts | Where-Object { $_.Name -like "$rule*" -and $_.Condition -eq 'Fired' -and -not ($current | Where-Object Id -eq $_.Id) })
if ($appAlerts.Count) { $appAlerts | Select-Object -First 6 | Format-Table -AutoSize | Out-String -Width 200 | Write-Host }
if ($current.Count) { Write-Ok "$($current[0].Name) fired at $(([datetime]$current[0].Fired).ToUniversalTime().ToString('HH:mm')) UTC for this inject (state $($current[0].State))" }
elseif ($stale.Count -and $injectedAt) { Write-Warn2 "$($stale[0].Name) is still Fired from BEFORE this inject: no new incident until it auto-resolves (docs/TROUBLESHOOTING.md#alerts)." }
elseif ($injectedAt) {
    $mins = [int]((Get-Date).ToUniversalTime() - $injectedAt).TotalMinutes
    $eta = if ($rule -like '*expiring') { '~5-15 min' } else { '~3-6 min' }
    Write-Info "No $rule alert for this inject yet ($mins min since inject; expect it at $eta)."
}
else { Write-Info 'Not injected (or reset): historical alerts only.' }
$dr = @(Get-FiredAlerts 'dr-lab-' -From $all | Where-Object { $_.Condition -eq 'Fired' })
if ($dr.Count) { $dr | Format-Table -AutoSize | Out-String -Width 200 | Write-Host; Write-Fail "$($dr.Count) Fired dr-lab-* alert(s) - an identity failure must NOT trip DR alerts" } else { Write-Ok 'No Fired dr-lab-* alerts (expected: failing over would not fix identity)' }
