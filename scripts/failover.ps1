#Requires -Version 7.2
<#
.SYNOPSIS
  DR runbook: fails the Orders API over from East US 2 (primary) to Central US (DR).

.DESCRIPTION
  The same ordered steps the sre-dr-cus agent proposes (and runs after approval in Review mode).
  Also the break-glass runbook for humans when the agent is unavailable.

    1. Pre-check DR health: DR APIM /health/ through the api-cus record (from the on-prem VM), DR APIM
       provisioning state, DR Container App status.
    2. Warm the DR Container App: min replicas 0 -> 1, wait for a running replica, then smoke-test
       /orders-api/orders on the DR gateway with a real JWT (guardrail: no DNS cutover before this passes).
    3. Optional (-PromoteApim): DR APIM Developer -> Premium (1 unit). 30-60+ minutes.
    4. Internal path: update the private DNS A record 'api' to the DR APIM private IP (update, never delete).
    5. Verify from the on-prem VM: name resolves to the DR IP and calls return 200 from Central US.
    6. Internet path: report Front Door origin state/health (Front Door fails over by itself and
       returns to the primary ~1 min after it is healthy again). -ForceFrontDoor (opt-in, for region-pinned
       writable data) disables the primary origin until failback.ps1 re-enables it; expect 3-20 min to take
       effect each way, because origin state is a Front Door configuration change.

  Every step is logged with a UTC timestamp; a summary is written to .lab-state.json (lastFailover).
  Use -WhatIf to print the plan without changing anything (read-only checks still run).

.EXAMPLE
  ./scripts/failover.ps1 -WhatIf
.EXAMPLE
  ./scripts/failover.ps1 -Confirm:$false
.EXAMPLE
  ./scripts/failover.ps1 -PromoteApim -ForceFrontDoor
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [switch]$PromoteApim,
    [switch]$ForceFrontDoor,
    # Continue even if a pre-check / smoke test fails (break-glass). Also skips confirmation prompts.
    [switch]$Force,
    [int]$ReplicaTimeoutSeconds = 300,
    [int]$DnsTimeoutSeconds = 150
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# ConfirmImpact=High prompts on every step; without an interactive host (automation, pwsh -File from a job)
# the prompt throws a NullReferenceException. -Force is break-glass, so it implies -Confirm:$false.
if ($Force -and -not $PSBoundParameters.ContainsKey('Confirm')) { $ConfirmPreference = 'None' }
. "$PSScriptRoot\lib\common.ps1"
. "$PSScriptRoot\lib\runbook.ps1"
$o = Get-TfOutputs
$startedAt = (Get-Date).ToUniversalTime()
$rgDr = Get-RequiredOutput $o 'rg_dr'
$app = if ($o['aca_app_name']) { $o['aca_app_name'] } else { 'orders-api' }
$drIp = Get-RequiredOutput $o 'apim_dr_private_ip'
$primaryIp = Get-RequiredOutput $o 'apim_primary_private_ip'
$apiHost = Get-RequiredOutput $o 'api_hostname'
$zone = Get-ZoneName $o
$vm = @{ ResourceGroup = (Get-RequiredOutput $o 'rg_onprem'); VmName = (Get-RequiredOutput $o 'onprem_vm_name') }
$summary = [ordered]@{ action = 'failover'; startedAt = $startedAt.ToString('o'); whatIf = [bool]$WhatIfPreference; result = 'running' }

function Stop-Runbook([string]$Step, [string]$Message) {
    Write-RunbookLog $Step $Message 'fail'
    if ($Force) { Write-RunbookLog $Step '-Force set: continuing anyway' 'warn'; return }
    $summary.result = 'aborted'; $summary.finishedAt = (Get-Date).ToUniversalTime().ToString('o')
    Save-RunbookSummary 'lastFailover' $summary
    throw "Failover aborted at step '$Step': $Message (use -Force to override)"
}

Write-Step "Failover East US 2 -> Central US $(if ($WhatIfPreference) { '(WhatIf)' })"
$dnsBefore = Get-DnsRecordIp $o
$summary.dnsBefore = $dnsBefore
Write-RunbookLog 'context' "api.$zone currently -> $dnsBefore (primary $primaryIp, DR $drIp)"

# --- 1. Pre-check DR health -------------------------------------------------------------------
Write-Step '1. Pre-check DR health'
$apimState = Invoke-Az @('apim', 'show', '-g', $rgDr, '-n', (Get-RequiredOutput $o 'apim_dr_name'), '--query', '{state:provisioningState,sku:sku.name,capacity:sku.capacity}')
Write-RunbookLog 'precheck' "DR APIM $($o['apim_dr_name']): $($apimState.state), $($apimState.sku) x$($apimState.capacity)" $(if ($apimState.state -eq 'Succeeded') { 'ok' } else { 'warn' })
if ($apimState.state -ne 'Succeeded') { Stop-Runbook 'precheck' "DR APIM provisioning state is $($apimState.state)" }

$aca = Get-AcaStatus $rgDr $app
Write-RunbookLog 'precheck' "DR Container App $app`: $($aca.prov), $($aca.running), minReplicas=$($aca.min)" $(if ($aca.prov -eq 'Succeeded') { 'ok' } else { 'warn' })
if ($aca.prov -ne 'Succeeded') { Stop-Runbook 'precheck' "DR Container App provisioning state is $($aca.prov)" }

$healthScript = New-VmApiCallScript -Url "https://$apiHost/health/" -Anonymous -ConnectHost "api-cus.$zone"
$out = Invoke-VmRunCommand @vm -Script $healthScript
$h = @(ConvertFrom-VmApiCallOutput $out) | Select-Object -First 1
$resolved = Get-VmLineValue $out 'RESOLVE'
if ($h -and $h.status -eq 200) { Write-RunbookLog 'precheck' "DR gateway /health/ via api-cus ($resolved): 200 apim=$($h.apim) $($h.ms)ms" 'ok' }
else { Stop-Runbook 'precheck' "DR gateway /health/ via api-cus ($resolved) returned $(if ($h) { "$($h.status) $($h.err)" } else { 'no result' })" }

# --- 2. Warm DR Container App + smoke test -------------------------------------------------------
Write-Step '2. Scale DR Container App (min replicas 1) and smoke-test'
if ([int]$aca.min -ge 1) { Write-RunbookLog 'scale' "DR minReplicas already $($aca.min)" 'ok' }
elseif ($PSCmdlet.ShouldProcess("$rgDr/$app", 'Set min replicas to 1')) {
    Set-AcaMinReplicas $rgDr $app 1
    Write-RunbookLog 'scale' 'DR minReplicas 0 -> 1 requested' 'ok'
} else { Write-RunbookLog 'scale' "WhatIf: az containerapp update -n $app -g $rgDr --min-replicas 1" }

if (-not $WhatIfPreference) {
    $n = Wait-AcaReplicas $rgDr $app $ReplicaTimeoutSeconds
    if ($n -ge 1) { Write-RunbookLog 'scale' "$n DR replica(s) running" 'ok' } else { Stop-Runbook 'scale' "no running DR replica after ${ReplicaTimeoutSeconds}s" }
}

$smokeScript = New-VmApiCallScript -Url "https://$apiHost/orders-api/orders" -Audience $o['api_audience'] -ConnectHost "api-cus.$zone" -Count 2 -IntervalSeconds 2
$smoke = @(ConvertFrom-VmApiCallOutput (Invoke-VmRunCommand @vm -Script $smokeScript))
$smokeOk = @($smoke | Where-Object { $_.status -eq 200 }).Count
$smokeMsg = ($smoke | ForEach-Object { "$($_.status)/$($_.apim)/$($_.backend)" }) -join ', '
if ($smokeOk -ge 1) { Write-RunbookLog 'smoke' "DR /orders-api/orders with JWT: $smokeMsg" 'ok' }
elseif ($WhatIfPreference) { Write-RunbookLog 'smoke' "DR smoke test (DR may still be scaled to zero): $smokeMsg" 'warn' }
else { Stop-Runbook 'smoke' "DR smoke test failed: $smokeMsg" }
$summary.smokeTest = $smokeMsg

# --- 3. Optional APIM promotion ---------------------------------------------------------------
Write-Step '3. DR APIM tier'
if (-not $PromoteApim) { Write-RunbookLog 'promote' "Skipped (DR APIM stays $($apimState.sku)); use -PromoteApim for Premium" }
elseif ($apimState.sku -eq 'Premium') { Write-RunbookLog 'promote' 'DR APIM already Premium' 'ok' }
elseif ($PSCmdlet.ShouldProcess($o['apim_dr_name'], "Promote $($apimState.sku) -> Premium (1 unit, 30-60+ min)")) {
    Write-RunbookLog 'promote' 'Promoting DR APIM to Premium_1 (30-60+ minutes; gateway keeps serving)' 'warn'
    Invoke-Az @('apim', 'update', '-g', $rgDr, '-n', $o['apim_dr_name'], '--sku-name', 'Premium', '--sku-capacity', '1') | Out-Null
    Write-RunbookLog 'promote' 'DR APIM is Premium_1' 'ok'
} else { Write-RunbookLog 'promote' "WhatIf: az apim update -n $($o['apim_dr_name']) -g $rgDr --sku-name Premium --sku-capacity 1" }

# --- 4. DNS cutover ---------------------------------------------------------------------------------
Write-Step '4. Private DNS cutover (internal path)'
if ($dnsBefore -eq $drIp) { Write-RunbookLog 'dns' "api.$zone already points to DR ($drIp)" 'ok' }
elseif ($PSCmdlet.ShouldProcess("api.$zone", "Update A record $dnsBefore -> $drIp")) {
    Set-DnsRecordIp $o $drIp
    Write-RunbookLog 'dns' "api.$zone A $dnsBefore -> $drIp (TTL 30)" 'ok'
} else { Write-RunbookLog 'dns' "WhatIf: az network private-dns record-set a update -g $($o['rg_global']) -z $zone -n api --set aRecords[0].ipv4Address=$drIp" }

# --- 5. Verify from on-prem ----------------------------------------------------------------------
Write-Step '5. Verify from the on-prem VM'
if ($WhatIfPreference) { Write-RunbookLog 'verify' 'WhatIf: skipped' }
else {
    $verifyScript = (New-VmDnsWaitScript $apiHost $drIp $DnsTimeoutSeconds) + "`n" +
    (New-VmApiCallScript -Url "https://$apiHost/orders-api/orders" -Audience $o['api_audience'] -Count 3 -IntervalSeconds 2)
    $out = Invoke-VmRunCommand @vm -Script $verifyScript
    $dnsNow = Get-VmLineValue $out 'DNS'
    $calls = @(ConvertFrom-VmApiCallOutput $out)
    $okCalls = @($calls | Where-Object { $_.status -eq 200 }).Count
    Write-RunbookLog 'verify' "VM resolves $dnsNow $(Get-VmLineValue $out 'DIG')" $(if ($dnsNow -like "*=$drIp") { 'ok' } else { 'warn' })
    Write-RunbookLog 'verify' "on-prem calls: $okCalls/$($calls.Count) OK; $(($calls | ForEach-Object { "$($_.status) $($_.apim)/$($_.backend)" }) -join ', ')" $(if ($okCalls -eq $calls.Count -and $calls.Count) { 'ok' } else { 'warn' })
    $summary.verify = @{ resolved = $dnsNow; ok = $okCalls; total = $calls.Count }
}

# --- 6. Internet path (Front Door) --------------------------------------------------------------
Write-Step '6. Internet path (Azure Front Door)'
if (-not $o['frontdoor_profile_name']) { Write-RunbookLog 'afd' 'Internet ingress not deployed' }
else {
    $origins = Get-AfdOrigins $o
    $health = Get-AfdOriginHealth $o
    foreach ($org in $origins) {
        $hp = if ($health.ContainsKey($org.name)) { "$($health[$org.name])%" } else { 'n/a' }
        Write-RunbookLog 'afd' "origin $($org.name) priority $($org.priority) $($org.enabledState) health $hp"
    }
    $primaryOrigin = @($origins | Where-Object { $_.name -eq 'agw-eus2' }) | Select-Object -First 1
    if ($ForceFrontDoor) {
        if ($primaryOrigin -and $primaryOrigin.enabledState -eq 'Disabled') { Write-RunbookLog 'afd' 'agw-eus2 already Disabled' 'ok' }
        elseif ($PSCmdlet.ShouldProcess('agw-eus2', 'Disable primary Front Door origin')) {
            Set-AfdOriginState $o 'agw-eus2' 'Disabled'
            Write-RunbookLog 'afd' 'agw-eus2 origin Disabled (forced)' 'ok'
            $summary.frontDoorForced = $true
        } else { Write-RunbookLog 'afd' 'WhatIf: az afd origin update ... --origin-name agw-eus2 --enabled-state Disabled' }
    } else { Write-RunbookLog 'afd' 'Front Door fails over and back automatically on health probes (/health/deep, ~1 min each way); no action taken. Internet may return to agw-eus2 before private DNS is failed back - harmless for this stateless API. -ForceFrontDoor pins it to DR (slow: 3-20 min config propagation).' }
    try {
        $tok = Get-ClientCredentialsToken -TenantId $(if ($o['tenant_id']) { $o['tenant_id'] } else { (Get-LabState)['tenantId'] }) -ClientId $o['client_app_id'] -Audience $o['api_audience']
        $c = Invoke-LocalApiCall -Url "https://$($o['frontdoor_endpoint_hostname'])/orders-api/orders" -Token $tok
        Write-RunbookLog 'afd' "internet call: $($c.status) apim=$($c.apim) backend=$($c.backend) $($c.ms)ms $($c.err)" $(if ($c.status -eq 200) { 'ok' } else { 'warn' })
    } catch { Write-RunbookLog 'afd' "internet call skipped: $($_.Exception.Message)" 'warn' }
}

$summary.dnsAfter = Get-DnsRecordIp $o
$summary.result = if ($WhatIfPreference) { 'whatif' } else { 'completed' }
$summary.finishedAt = (Get-Date).ToUniversalTime().ToString('o')
Save-RunbookSummary 'lastFailover' $summary
Write-Step "Failover $($summary.result) in $([int]((Get-Date).ToUniversalTime() - $startedAt).TotalSeconds)s - summary saved to .lab-state.json (lastFailover)"
