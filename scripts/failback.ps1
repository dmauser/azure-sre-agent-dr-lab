#Requires -Version 7.2
<#
.SYNOPSIS
  DR runbook: fails the Orders API back from Central US (DR) to East US 2 (primary).

.DESCRIPTION
    1. Verify the primary is healthy: primary APIM /health/ and /orders-api/orders (with a JWT) through the
       api-eus2 record from the on-prem VM, primary Container App status.
    2. Internal path: private DNS A record 'api' back to the primary APIM private IP; verify from the VM.
    3. Internet path: re-enable the primary Front Door origin (agw-eus2) if it was disabled.
    4. Return DR to pilot light: DR Container App min replicas back to 0.
    5. Optional (-DemoteApim): DR APIM back to Developer (DR only; it is idle after failback).

  Every step is logged with a UTC timestamp; a summary is written to .lab-state.json (lastFailback).

.EXAMPLE
  ./scripts/failback.ps1 -WhatIf
.EXAMPLE
  ./scripts/failback.ps1 -Confirm:$false
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [switch]$DemoteApim,
    # Continue even if the primary health check fails. Also skips confirmation prompts.
    [switch]$Force,
    [int]$DnsTimeoutSeconds = 150
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# See failover.ps1: -Force implies -Confirm:$false so the runbook works without an interactive host.
if ($Force -and -not $PSBoundParameters.ContainsKey('Confirm')) { $ConfirmPreference = 'None' }
. "$PSScriptRoot\lib\common.ps1"
. "$PSScriptRoot\lib\runbook.ps1"
$o = Get-TfOutputs
$startedAt = (Get-Date).ToUniversalTime()
$rgDr = Get-RequiredOutput $o 'rg_dr'
$rgPrimary = Get-RequiredOutput $o 'rg_primary'
$app = if ($o['aca_app_name']) { $o['aca_app_name'] } else { 'orders-api' }
$primaryIp = Get-RequiredOutput $o 'apim_primary_private_ip'
$apiHost = Get-RequiredOutput $o 'api_hostname'
$zone = Get-ZoneName $o
$vm = @{ ResourceGroup = (Get-RequiredOutput $o 'rg_onprem'); VmName = (Get-RequiredOutput $o 'onprem_vm_name') }
$summary = [ordered]@{ action = 'failback'; startedAt = $startedAt.ToString('o'); whatIf = [bool]$WhatIfPreference; result = 'running' }

Write-Step "Failback Central US -> East US 2 $(if ($WhatIfPreference) { '(WhatIf)' })"
$dnsBefore = Get-DnsRecordIp $o
$summary.dnsBefore = $dnsBefore
Write-RunbookLog 'context' "api.$zone currently -> $dnsBefore (primary $primaryIp)"

# --- 1. Primary health -------------------------------------------------------------------------------
Write-Step '1. Verify primary health'
$aca = Get-AcaStatus $rgPrimary $app
Write-RunbookLog 'precheck' "Primary Container App: $($aca.prov), $($aca.running), minReplicas=$($aca.min)" $(if ($aca.prov -eq 'Succeeded') { 'ok' } else { 'warn' })
$script = (New-VmApiCallScript -Url "https://$apiHost/health/" -Anonymous -ConnectHost "api-eus2.$zone") + "`n" +
(New-VmApiCallScript -Url "https://$apiHost/orders-api/orders" -Audience $o['api_audience'] -ConnectHost "api-eus2.$zone" -Count 2)
$calls = @(ConvertFrom-VmApiCallOutput (Invoke-VmRunCommand @vm -Script $script))
$msg = ($calls | ForEach-Object { "$($_.status)/$($_.apim)/$($_.backend)" }) -join ', '
$healthy = $calls.Count -ge 2 -and @($calls | Where-Object { $_.status -ne 200 }).Count -eq 0
if ($healthy) { Write-RunbookLog 'precheck' "Primary gateway via api-eus2: $msg" 'ok' }
else {
    Write-RunbookLog 'precheck' "Primary gateway via api-eus2 not healthy: $msg" 'fail'
    if (-not $Force) {
        $summary.result = 'aborted'; $summary.finishedAt = (Get-Date).ToUniversalTime().ToString('o')
        Save-RunbookSummary 'lastFailback' $summary
        throw 'Primary is not healthy; failback aborted (fix the primary or use -Force).'
    }
    Write-RunbookLog 'precheck' '-Force set: continuing anyway' 'warn'
}

# --- 2. DNS back to primary ----------------------------------------------------------------------
Write-Step '2. Private DNS back to primary'
if ($dnsBefore -eq $primaryIp) { Write-RunbookLog 'dns' "api.$zone already points to primary ($primaryIp)" 'ok' }
elseif ($PSCmdlet.ShouldProcess("api.$zone", "Update A record $dnsBefore -> $primaryIp")) {
    Set-DnsRecordIp $o $primaryIp
    Write-RunbookLog 'dns' "api.$zone A $dnsBefore -> $primaryIp" 'ok'
} else { Write-RunbookLog 'dns' "WhatIf: az network private-dns record-set a update -g $($o['rg_global']) -z $zone -n api --set aRecords[0].ipv4Address=$primaryIp" }

if (-not $WhatIfPreference) {
    $verifyScript = (New-VmDnsWaitScript $apiHost $primaryIp $DnsTimeoutSeconds) + "`n" +
    (New-VmApiCallScript -Url "https://$apiHost/orders-api/orders" -Audience $o['api_audience'] -Count 2)
    $out = Invoke-VmRunCommand @vm -Script $verifyScript
    $calls = @(ConvertFrom-VmApiCallOutput $out)
    Write-RunbookLog 'verify' "VM resolves $(Get-VmLineValue $out 'DNS'); calls: $(($calls | ForEach-Object { "$($_.status) $($_.apim)/$($_.backend)" }) -join ', ')" `
        $(if (@($calls | Where-Object { $_.status -eq 200 }).Count -eq $calls.Count -and $calls.Count) { 'ok' } else { 'warn' })
}

# --- 3. Front Door primary origin ------------------------------------------------------------------
Write-Step '3. Front Door primary origin'
if (-not $o['frontdoor_profile_name']) { Write-RunbookLog 'afd' 'Internet ingress not deployed' }
else {
    $primaryOrigin = @(Get-AfdOrigins $o | Where-Object { $_.name -eq 'agw-eus2' }) | Select-Object -First 1
    if (-not $primaryOrigin) { Write-RunbookLog 'afd' 'origin agw-eus2 not found' 'warn' }
    elseif ($primaryOrigin.enabledState -eq 'Enabled') { Write-RunbookLog 'afd' 'agw-eus2 origin Enabled - internet returns automatically on health probes' 'ok' }
    elseif ($PSCmdlet.ShouldProcess('agw-eus2', 'Re-enable primary Front Door origin')) {
        Set-AfdOriginState $o 'agw-eus2' 'Enabled'
        Write-RunbookLog 'afd' 'agw-eus2 origin re-enabled (removed a manual -ForceFrontDoor pin; applies in 3-20 min)' 'ok'
    } else { Write-RunbookLog 'afd' 'WhatIf: az afd origin update ... --origin-name agw-eus2 --enabled-state Enabled' }
}

# --- 4. DR back to pilot light -----------------------------------------------------------------------
Write-Step '4. DR Container App back to min replicas 0'
$drAca = Get-AcaStatus $rgDr $app
if ([int]$drAca.min -eq 0) { Write-RunbookLog 'scale' 'DR minReplicas already 0' 'ok' }
elseif ($PSCmdlet.ShouldProcess("$rgDr/$app", 'Set min replicas to 0')) {
    Set-AcaMinReplicas $rgDr $app 0
    Write-RunbookLog 'scale' "DR minReplicas $($drAca.min) -> 0" 'ok'
} else { Write-RunbookLog 'scale' "WhatIf: az containerapp update -n $app -g $rgDr --min-replicas 0" }

# --- 5. Optional APIM demotion ----------------------------------------------------------------------
if ($DemoteApim) {
    Write-Step '5. DR APIM back to Developer'
    $sku = Invoke-Az @('apim', 'show', '-g', $rgDr, '-n', $o['apim_dr_name'], '--query', 'sku.name', '-o', 'tsv') -Raw
    if ($sku -eq 'Developer') { Write-RunbookLog 'demote' 'DR APIM already Developer' 'ok' }
    elseif ($PSCmdlet.ShouldProcess($o['apim_dr_name'], "Demote $sku -> Developer (DR gateway downtime; it is idle)")) {
        Invoke-Az @('apim', 'update', '-g', $rgDr, '-n', $o['apim_dr_name'], '--sku-name', 'Developer', '--sku-capacity', '1') | Out-Null
        Write-RunbookLog 'demote' "DR APIM $sku -> Developer" 'ok'
    }
}

$summary.dnsAfter = Get-DnsRecordIp $o
$summary.result = if ($WhatIfPreference) { 'whatif' } else { 'completed' }
$summary.finishedAt = (Get-Date).ToUniversalTime().ToString('o')
Save-RunbookSummary 'lastFailback' $summary
Write-Step "Failback $($summary.result) - summary saved to .lab-state.json (lastFailback)"
