#Requires -Version 7.2
<#
.SYNOPSIS
  End-to-end validation of the DR lab (baseline state). Prints a PASS/FAIL table and exits non-zero on failure.

.DESCRIPTION
  Checks:
    - resource groups, both APIM instances (Succeeded), both Container Apps
    - private DNS: api -> primary APIM IP, api-eus2 / api-cus -> the regional IPs
    - on-prem VM: api-probe.timer active, internal call 200 (x-apim-region), anonymous call 401
    - ApiProbe_CL has rows from the last 10 minutes; the latest client-app row has AuthStage 'ok' (empty = WARN, ingestion lag)
    - internet path through Front Door: 200 with token, 401 anonymous (unless internet ingress is off)
    - dr-lab-* and app-lab-* alert rules exist, Chaos experiment exists (if enabled), SRE agents exist (if deployed)
    - Key Vault secret orders-client-secret exists and its newest version has no lab-scenario tag (S10 left behind)
    - no in-region fault left behind: no FAULT_* env vars on either orders-api, no operation-level getOrder policy
    - the "DR Lab - Regional Failover" Azure Monitor workbook exists and has content
    - Scenario Controller (if deployed): /healthz ok with no failing sources, / redirects to Entra sign-in

.EXAMPLE
  ./scripts/validate.ps1
.EXAMPLE
  ./scripts/validate.ps1 -SkipVm -SkipInternet
#>
[CmdletBinding()]
param(
    [switch]$SkipVm,
    [switch]$SkipInternet,
    [int]$ProbeMinutes = 10
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\common.ps1"
. "$PSScriptRoot\lib\runbook.ps1"
$o = Get-TfOutputs -Refresh
$results = [System.Collections.Generic.List[object]]::new()

function Test-Check([string]$CheckName, [scriptblock]$CheckBlock) {
    try {
        $res = & $CheckBlock
        $pass = [bool]$res.pass
        $detail = [string]$res.detail
        $warn = $pass -and [bool]$res.warn
    } catch { $pass = $false; $warn = $false; $detail = $_.Exception.Message.Split("`n")[0] }
    $results.Add([pscustomobject]@{ Result = $(if ($warn) { 'WARN' } elseif ($pass) { 'PASS' } else { 'FAIL' }); Check = $CheckName; Detail = $detail })
    if ($warn) { Write-Warn2 "$CheckName - $detail" } elseif ($pass) { Write-Ok "$CheckName - $detail" } else { Write-Fail "$CheckName - $detail" }
}
# -Warn: the check passes but is reported as WARN (does not fail the run).
function New-CheckResult([bool]$Pass, [string]$Detail, [switch]$Warn) { @{ pass = $Pass; detail = $Detail; warn = [bool]$Warn } }

$app = if ($o['aca_app_name']) { $o['aca_app_name'] } else { 'orders-api' }
$zone = Get-ZoneName $o

Write-Step 'Resources'
foreach ($k in 'rg_global', 'rg_primary', 'rg_dr', 'rg_onprem') {
    $rg = Get-RequiredOutput $o $k
    Test-Check "Resource group $rg" { $e = Invoke-Az @('group', 'exists', '-n', $rg) -Raw; New-CheckResult ($e -eq 'true') "exists=$e" }
}
foreach ($p in @(@{ rg = 'rg_primary'; n = 'apim_primary_name' }, @{ rg = 'rg_dr'; n = 'apim_dr_name' })) {
    $rg = $o[$p.rg]; $name = $o[$p.n]
    Test-Check "APIM $name" {
        $a = Invoke-Az @('apim', 'show', '-g', $rg, '-n', $name, '--query', '{s:provisioningState,sku:sku.name,ip:privateIpAddresses[0],vnet:virtualNetworkType}')
        New-CheckResult ($a.s -eq 'Succeeded' -and $a.vnet -eq 'Internal') "$($a.s), $($a.sku), $($a.vnet), $($a.ip)"
    }
}
foreach ($rgKey in 'rg_primary', 'rg_dr') {
    $rg = $o[$rgKey]
    Test-Check "Container App $rg/$app" {
        $a = Get-AcaStatus $rg $app
        New-CheckResult ($a.prov -eq 'Succeeded') "$($a.prov), $($a.running), min=$($a.min) max=$($a.max)"
    }
    Test-Check "No fault injection on $rg/$app" {
        $envs = @(Invoke-Az @('containerapp', 'show', '-g', $rg, '-n', $app, '--query', 'properties.template.containers[0].env'))
        $faults = @($envs | Where-Object { ([string]$_['name']).StartsWith('FAULT_') } | ForEach-Object { "$($_['name'])=$($_['value'])" })
        $ver = @($envs | Where-Object { $_['name'] -eq 'APP_VERSION' } | ForEach-Object { $_['value'] }) -join ''
        New-CheckResult (-not $faults.Count) "APP_VERSION=$ver$(if ($faults.Count) { "; faults: $($faults -join ', ')" })"
    }
}
Test-Check 'No out-of-band getOrder policy (S08)' {
    $p = Invoke-AzRest -Method get -Url "/subscriptions/$(Get-LabSubscriptionId)/resourceGroups/$($o['rg_primary'])/providers/Microsoft.ApiManagement/service/$($o['apim_primary_name'])/apis/orders-api/operations/getOrder/policies/policy?api-version=2022-08-01" -AllowFail
    New-CheckResult (-not $p) $(if ($p) { 'operation-level policy present - run scenarios/s08-apim-throttling/reset.ps1' } else { 'none (baseline)' })
}

Write-Step 'Private DNS'
Test-Check "DNS api.$zone -> primary" {
    $ip = Get-DnsRecordIp $o 'api'; New-CheckResult ($ip -eq $o['apim_primary_private_ip']) "$ip (expected $($o['apim_primary_private_ip']))"
}
Test-Check "DNS api-eus2.$zone" { $ip = Get-DnsRecordIp $o 'api-eus2'; New-CheckResult ($ip -eq $o['apim_primary_private_ip']) "$ip" }
Test-Check "DNS api-cus.$zone" { $ip = Get-DnsRecordIp $o 'api-cus'; New-CheckResult ($ip -eq $o['apim_dr_private_ip']) "$ip" }

if (-not $SkipVm) {
    Write-Step 'On-prem VM (run-command)'
    $apiHost = Get-RequiredOutput $o 'api_hostname'
    $script = "echo `"##TIMER `$(systemctl is-active api-probe.timer 2>&1)`"`n" +
    (New-VmApiCallScript -Url "https://$apiHost/orders-api/orders" -Audience $o['api_audience'] -Count 2 -IntervalSeconds 1) + "`n" +
    (New-VmApiCallScript -Url "https://$apiHost/orders-api/orders" -Anonymous)
    $vmOut = ''
    Test-Check 'VM run-command' {
        $script:vmOut = Invoke-VmRunCommand -ResourceGroup $o['rg_onprem'] -VmName $o['onprem_vm_name'] -Script $script
        New-CheckResult ([bool]$script:vmOut) 'executed'
    }
    $vmOut = $script:vmOut
    $calls = @(ConvertFrom-VmApiCallOutput $vmOut)
    Test-Check 'VM api-probe.timer' { $t = Get-VmLineValue $vmOut 'TIMER'; New-CheckResult ($t -eq 'active') $t }
    Test-Check 'Internal call with token (200)' {
        $ok = @($calls | Select-Object -First 2 | Where-Object { $_.status -eq 200 -and $_.apim })
        New-CheckResult ($ok.Count -ge 1) (($calls | Select-Object -First 2 | ForEach-Object { "$($_.status) apim=$($_.apim) backend=$($_.backend) $($_.ms)ms" }) -join '; ')
    }
    Test-Check 'Internal call anonymous (401)' {
        $a = @($calls) | Select-Object -Last 1; New-CheckResult ($calls.Count -ge 3 -and $a.status -eq 401) "$(if ($a) { $a.status })"
    }
}

Write-Step "Probe telemetry (last $ProbeMinutes min)"
Test-Check 'ApiProbe_CL rows' {
    $rows = @(Get-ProbeSummary $o $ProbeMinutes)
    $total = ($rows | ForEach-Object { [int]$_['Total'] } | Measure-Object -Sum).Sum
    New-CheckResult ($total -gt 0) "$total rows; $(($rows | ForEach-Object { "$($_['Target'])=$($_['Ok'])/$($_['Total'])" }) -join ', ')"
}
Test-Check 'Client app probe (S10 identity)' {
    $q = @"
ApiProbe_CL
| where TimeGenerated > ago(${ProbeMinutes}m) and Target == 'client-app'
| summarize Total = count(), Ok = countif(Status == 200), arg_max(TimeGenerated, Status, AuthStage, SecretExpiresInDays, Error)
| where Total > 0
"@
    $r = @(Invoke-LawQuery -WorkspaceId (Get-RequiredOutput $o 'law_customer_id') -Query $q -Timespan 'PT1H') | Select-Object -First 1
    if (-not $r) { return New-CheckResult $false "no client-app rows in the last $ProbeMinutes min (client-probe.timer on the VM?)" }
    $stage = [string]$r['AuthStage']
    $detail = "$($r['Ok'])/$($r['Total']) ok; latest status=$($r['Status']) AuthStage=$(if ($stage) { $stage } else { '<empty>' }) SecretExpiresInDays=$($r['SecretExpiresInDays'])"
    # Empty AuthStage = the new column is not populated yet (DCR propagation lag after deploy): warn, do not fail.
    if (-not $stage) { return New-CheckResult ([int]$r['Status'] -eq 200) "$detail (AuthStage not ingested yet)" -Warn }
    New-CheckResult ($stage -eq 'ok') $(if ($stage -eq 'ok') { $detail } else { "$detail; $(([string]$r['Error']).Substring(0, [Math]::Min(160, ([string]$r['Error']).Length)))" })
}

if (-not $SkipInternet -and $o['frontdoor_endpoint_hostname']) {
    Write-Step 'Internet path (Front Door)'
    $url = "https://$($o['frontdoor_endpoint_hostname'])/orders-api/orders"
    Test-Check 'Internet call with token (200)' {
        $tenant = if ($o['tenant_id']) { $o['tenant_id'] } else { (Get-LabState)['tenantId'] }
        $tok = Get-ClientCredentialsToken -TenantId $tenant -ClientId (Get-RequiredOutput $o 'client_app_id') -Audience (Get-RequiredOutput $o 'api_audience')
        $c = Invoke-LocalApiCall -Url $url -Token $tok
        New-CheckResult ($c.status -eq 200 -and $c.apim) "$($c.status) apim=$($c.apim) backend=$($c.backend) $($c.ms)ms $($c.err)"
    }
    Test-Check 'Internet call anonymous (401)' { $c = Invoke-LocalApiCall -Url $url; New-CheckResult ($c.status -eq 401) "$($c.status) $($c.err)" }
    Test-Check 'Front Door origins' {
        $org = @(Get-AfdOrigins $o)
        New-CheckResult ($org.Count -ge 2 -and -not @($org | Where-Object { $_.enabledState -ne 'Enabled' }).Count) (($org | ForEach-Object { "$($_.name):p$($_.priority):$($_.enabledState)" }) -join ', ')
    }
}

Write-Step 'Alerts, Chaos, SRE agents'
Test-Check 'dr-lab-* alert rules' {
    $names = @()
    $names += @(Invoke-Az @('monitor', 'scheduled-query', 'list', '-g', $o['rg_global'], '--query', '[].name') -AllowFail)
    $names += @(Invoke-Az @('monitor', 'metrics', 'alert', 'list', '-g', $o['rg_global'], '--query', '[].name') -AllowFail)
    $names += @(Invoke-Az @('monitor', 'activity-log', 'alert', 'list', '-g', $o['rg_global'], '--query', '[].name') -AllowFail)
    $lab = @($names | Where-Object { $_ -like 'dr-lab-*' })
    $script:alertNames = $names
    New-CheckResult ($lab.Count -gt 0) "$($lab.Count): $($lab -join ', ')"
}
Test-Check 'app-lab-* in-region alert rules' {
    # 6 log-search rules (5xx/latency/429 x 2 regions) + 3 Container Apps metric rules (restarts x 2, replicas primary)
    # + 2 global identity rules (app-lab-client-auth-failures, app-lab-client-secret-expiring)
    # Ownership is region-local: every app-lab-* response-plan token in incident-filters.json (ops: -eus2 + app-lab-client-,
    # DR: -cus) must match a deployed rule, otherwise that plan can never fire.
    $app = @($script:alertNames | Where-Object { $_ -like 'app-lab-*' })
    $filters = Get-Content (Join-Path $PSScriptRoot '..\sre-agent\incident-filters.json') -Raw | ConvertFrom-Json -AsHashtable
    $tokens = @(foreach ($k in 'ops', 'dr') { foreach ($f in @($filters[$k])) { @($f['titleContainsAny']) + @($f['titleContains']) } }) |
        Where-Object { $_ -like 'app-lab-*' } | Sort-Object -Unique
    $missing = @($tokens | Where-Object { $t = $_; -not @($app | Where-Object { $_.Contains($t) }).Count })
    New-CheckResult ($app.Count -ge 11 -and -not $missing.Count) "$($app.Count): $($app -join ', ')$(if ($missing.Count) { "; no rule for plan(s) $($missing -join ', ')" })"
}
if ($o['key_vault_name']) {
    Test-Check 'Key Vault client secret (no S10 injection)' {
        $kv = $o['key_vault_name']
        $name = if ($o['client_secret_kv_name']) { $o['client_secret_kv_name'] } else { 'orders-client-secret' }
        $v = @(Invoke-Az @('keyvault', 'secret', 'list-versions', '--vault-name', $kv, '--name', $name, '--query', '[].{id:id,created:attributes.created,enabled:attributes.enabled,expires:attributes.expires,tags:tags}'))
        if (-not $v.Count) { return New-CheckResult $false "$kv/$name not found" }
        $newest = $v | Sort-Object { [datetime]$_['created'] } -Descending | Select-Object -First 1
        $tags = if ($newest['tags']) { $newest['tags'] } else { @{} }
        $injected = $tags.ContainsKey('lab-scenario')
        New-CheckResult (-not $injected) "$kv/$name $($v.Count) version(s); newest $(($newest['id'] -split '/')[-1]) created $($newest['created']) expires $($newest['expires'])$(if ($injected) { "; tag lab-scenario=$($tags['lab-scenario']) - run scenarios/s10-app-identity-failure/reset.ps1" })"
    }
}
if ($o['chaos_experiment_id']) {
    Test-Check 'Chaos experiment' {
        $e = Invoke-AzRest -Method get -Url "$($o['chaos_experiment_id'])?api-version=2024-01-01"
        New-CheckResult ([bool]$e) "$($e['name']) ($($e['properties']['provisioningState']))"
    }
}
if ($o['workbook_id']) {
    Test-Check 'Workbook (DR Lab - Regional Failover)' {
        $w = Invoke-AzRest -Method get -Url $o['workbook_id'] -UrlParameters @('api-version=2022-04-01', 'canFetchContent=true')
        $items = @(($w['properties']['serializedData'] | ConvertFrom-Json).items).Count
        New-CheckResult ($items -gt 0) "$($w['properties']['displayName']) ($items sections)"
    }
}
if ($o['controller_url']) {
    Write-Step 'Scenario Controller'
    $ctl = $o['controller_url'].TrimEnd('/')
    Test-Check 'Controller /healthz (anonymous)' {
        $h = Invoke-RestMethod -Uri "$ctl/healthz" -TimeoutSec 30
        $failing = @($h.failingSources)
        New-CheckResult ([bool]$h.ok -and -not $failing.Count) "ok=$($h.ok) snapshot=$($h.snapshot) failing=[$($failing -join ',')] probe=$($h.internetProbe)"
    }
    Test-Check 'Controller requires Entra sign-in' {
        $r = Invoke-WebRequest -Uri "$ctl/" -MaximumRedirection 0 -SkipHttpErrorCheck -TimeoutSec 30 -ErrorAction SilentlyContinue
        $loc = [string](@($r.Headers['Location'])[0])
        New-CheckResult ($r.StatusCode -in 301, 302 -and $loc -like 'https://login.microsoftonline.com/*') "$($r.StatusCode) -> $(($loc -split '\?')[0])"
    }
}
foreach ($a in 'ops', 'dr') {
    $id = $o["sre_${a}_agent_id"]
    if (-not $id) { continue }
    Test-Check "SRE agent $($o["sre_${a}_agent_name"])" {
        $r = Invoke-AzRest -Method get -Url "${id}?api-version=2026-01-01"
        New-CheckResult ([bool]$r) "$($r['properties']['provisioningState']) $($o["sre_${a}_agent_endpoint"])"
    }
}

Write-Host ''
$results | Format-Table -AutoSize -Wrap | Out-String -Width 220 | Write-Host
$failed = @($results | Where-Object Result -eq 'FAIL').Count
if ($failed) { Write-Fail "$failed of $($results.Count) checks failed"; exit 1 }
Write-Ok "All $($results.Count) checks passed"
