#Requires -Version 7.2
<#
.SYNOPSIS
  Calls the Orders API through the internal (on-prem) path, the internet (Front Door) path, or both.

.DESCRIPTION
  internal : api.contoso.internal only resolves inside the lab, so the call runs ON the on-prem VM through
             `az vm run-command invoke`. The VM gets a token for the API audience from IMDS (its managed
             identity holds the Orders.Read app role) and trusts the lab CA at /etc/ssl/lab/ca.pem.
  internet : runs from this machine against https://<frontdoor-endpoint>/orders-api/orders with a
             client-credentials token for the orders-client app (secret read from terraform output, never stored).

  Prints one row per call: status, x-apim-region, x-backend-region and latency.

.PARAMETER Path
  internal | internet | both
.PARAMETER Count
  Number of calls per path.
.PARAMETER IntervalSeconds
  Delay between calls.
.PARAMETER Anonymous
  Call without a token (expect HTTP 401 from validate-jwt).
.PARAMETER Endpoint
  API path to call (default /orders-api/orders).

.EXAMPLE
  ./scripts/call-api.ps1 -Path both -Count 5
.EXAMPLE
  ./scripts/call-api.ps1 -Path internet -Anonymous
#>
[CmdletBinding()]
param(
    [ValidateSet('internal', 'internet', 'both')][string]$Path = 'both',
    [ValidateRange(1, 100)][int]$Count = 3,
    [ValidateRange(0, 60)][int]$IntervalSeconds = 2,
    [switch]$Anonymous,
    [string]$Endpoint = '/orders-api/orders',
    [switch]$PassThru
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\common.ps1"
$o = Get-TfOutputs
$rows = [System.Collections.Generic.List[object]]::new()

if ($Path -in 'internal', 'both') {
    $url = "https://$(Get-RequiredOutput $o 'api_hostname')$Endpoint"
    Write-Step "Internal path: $url (from $($o['onprem_vm_name']) via Run Command)"
    $script = New-VmApiCallScript -Url $url -Audience $o['api_audience'] -Count $Count -IntervalSeconds $IntervalSeconds -Anonymous:$Anonymous
    $out = Invoke-VmRunCommand -ResourceGroup (Get-RequiredOutput $o 'rg_onprem') -VmName (Get-RequiredOutput $o 'onprem_vm_name') -Script $script
    foreach ($line in ($out -split "`n" | Where-Object { $_ -like '##WARN*' })) { Write-Warn2 $line.Substring(7) }
    $calls = ConvertFrom-VmApiCallOutput $out
    if (-not $calls.Count) { Write-Warn2 "No result lines from the VM. Output:`n$out`n$script:LastRunCommandStderr" }
    foreach ($c in $calls) {
        $rows.Add([pscustomobject]@{ Path = 'internal'; '#' = $c.i; Status = $c.status; ApimRegion = $c.apim; BackendRegion = $c.backend; LatencyMs = $c.ms; Detail = if ($c.err) { $c.err } else { "ip $($c.ip)" } })
    }
}

if ($Path -in 'internet', 'both') {
    if (-not $o['frontdoor_endpoint_hostname']) {
        Write-Warn2 'Internet ingress not deployed (frontdoor_endpoint_hostname is empty); skipping.'
    } else {
        $url = "https://$($o['frontdoor_endpoint_hostname'])$Endpoint"
        Write-Step "Internet path: $url (from this machine)"
        $token = $null
        if (-not $Anonymous) {
            $tenant = if ($o['tenant_id']) { $o['tenant_id'] } else { (Get-LabState)['tenantId'] }
            $token = Get-ClientCredentialsToken -TenantId $tenant -ClientId (Get-RequiredOutput $o 'client_app_id') -Audience (Get-RequiredOutput $o 'api_audience')
        }
        for ($i = 1; $i -le $Count; $i++) {
            $c = Invoke-LocalApiCall -Url $url -Token $token
            $rows.Add([pscustomobject]@{ Path = 'internet'; '#' = $i; Status = $c.status; ApimRegion = $c.apim; BackendRegion = $c.backend; LatencyMs = $c.ms; Detail = $c.err })
            if ($i -lt $Count -and $IntervalSeconds) { Start-Sleep -Seconds $IntervalSeconds }
        }
    }
}

$rows | Format-Table -AutoSize | Out-String -Width 220 | Write-Host
$bad = @($rows | Where-Object { $_.Status -ne $(if ($Anonymous) { 401 } else { 200 }) })
if ($bad.Count) { Write-Warn2 "$($bad.Count)/$($rows.Count) call(s) did not return $(if ($Anonymous) { '401' } else { '200' })" }
elseif ($rows.Count) { Write-Ok "$($rows.Count) call(s) returned $(if ($Anonymous) { '401 (token required, as expected)' } else { '200' })" }
if ($PassThru) { return $rows }
