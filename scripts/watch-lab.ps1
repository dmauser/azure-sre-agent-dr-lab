#Requires -Version 7.2
<#
.SYNOPSIS
  Live monitor of the lab from this machine: one line per tick showing which region serves traffic and the
  failover control points. Use it in a side terminal while a scenario, failover or failback runs.

.DESCRIPTION
  Every -IntervalSeconds (fast, data plane):
    internet  authenticated GET https://<frontdoor-endpoint>/orders-api/orders from this machine
              (client-credentials token for orders-client, refreshed automatically) -> status, x-apim-region,
              x-backend-region, latency.
  Every -StateEverySeconds (slower, control plane):
    dns       private A record api.<zone> -> PRIMARY (East US 2 APIM IP) or DR (Central US APIM IP)
    afd       Front Door origin states (agw-eus2 / agw-cus Enabled or Disabled)
    drMin     orders-api minReplicas in Central US (0 = warm standby, 1 = failed over)
  With -Probes, also the last on-prem probe row per path from ApiProbe_CL (internal path, ~1-3 min ingestion lag).

  Lines are colored: green = 200 from East US 2, yellow = 200 from Central US (failed over), red = error.
  Read-only: never changes anything. Ctrl+C to stop.

.PARAMETER IntervalSeconds
  Delay between internet calls (default 5).
.PARAMETER StateEverySeconds
  How often to refresh DNS / Front Door / DR replicas (default 30).
.PARAMETER Probes
  Also show the latest on-prem probe results (internal path) from Log Analytics.
.PARAMETER Endpoint
  API path to call (default /orders-api/orders; /health/deep needs no token).

.EXAMPLE
  ./scripts/watch-lab.ps1
.EXAMPLE
  ./scripts/watch-lab.ps1 -IntervalSeconds 10 -Probes
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 300)][int]$IntervalSeconds = 5,
    [ValidateRange(10, 600)][int]$StateEverySeconds = 30,
    [switch]$Probes,
    [string]$Endpoint = '/orders-api/orders'
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\common.ps1"
. "$PSScriptRoot\lib\runbook.ps1"

$o = Get-TfOutputs
$fd = $o['frontdoor_endpoint_hostname']
$primaryIp = Get-RequiredOutput $o 'apim_primary_private_ip'
$drIp = Get-RequiredOutput $o 'apim_dr_private_ip'
$zone = Get-ZoneName $o
$tenant = if ($o['tenant_id']) { $o['tenant_id'] } else { (Get-LabState)['tenantId'] }
$needsToken = $Endpoint -notlike '/health*'

Write-Step "Watching the lab (Ctrl+C to stop)"
if ($fd) { Write-Info "internet : https://$fd$Endpoint every ${IntervalSeconds}s" } else { Write-Warn2 'Internet ingress not deployed: only control-plane state is shown' }
Write-Info "state    : DNS api.$zone (PRIMARY=$primaryIp, DR=$drIp), Front Door origins, DR minReplicas every ${StateEverySeconds}s"
Write-Info 'colors   : green = East US 2, yellow = Central US (failed over), red = error'
Write-Host ''

$token = $null; $tokenAt = [datetime]::MinValue
$state = 'state pending'; $stateAt = [datetime]::MinValue
$probe = ''

while ($true) {
    $now = Get-Date
    if (($now - $stateAt).TotalSeconds -ge $StateEverySeconds) {
        $ip = Invoke-Az @('network', 'private-dns', 'record-set', 'a', 'show', '-g', $o['rg_global'], '-z', $zone, '-n', 'api',
            '--query', 'aRecords[0].ipv4Address', '-o', 'tsv') -Raw -AllowFail
        $dns = switch ("$ip".Trim()) { $primaryIp { 'PRIMARY' } $drIp { 'DR' } default { "?$ip" } }
        $afd = (@(Get-AfdOrigins $o) | ForEach-Object { "$($_.name)=$(if ($_.enabledState -eq 'Enabled') { 'on' } else { 'OFF' })" }) -join ' '
        $min = Invoke-Az @('containerapp', 'show', '-n', 'orders-api', '-g', $o['rg_dr'],
            '--query', 'properties.template.scale.minReplicas', '-o', 'tsv') -Raw -AllowFail
        $state = "dns=$dns afd[$afd] drMin=$("$min".Trim())"
        if ($Probes) {
            $rows = @(Get-ProbeSummary $o 3)
            $probe = ($rows | ForEach-Object { "$($_.Target):$($_.LastStatus)/$($_.ApimRegion)" }) -join ' '
            if (-not $probe) { $probe = 'probe:none(3m)' }
        }
        $stateAt = $now
    }

    $call = ''; $color = 'Gray'
    if ($fd) {
        if ($needsToken -and ((-not $token) -or ($now - $tokenAt).TotalMinutes -ge 45)) {
            try {
                $token = Get-ClientCredentialsToken -TenantId $tenant -ClientId (Get-RequiredOutput $o 'client_app_id') -Audience (Get-RequiredOutput $o 'api_audience')
                $tokenAt = $now
            } catch { $token = $null; Write-Warn2 "token: $($_.Exception.Message)" }
        }
        $c = Invoke-LocalApiCall -Url "https://$fd$Endpoint" -Token $token
        $call = '{0,3} {1,-10} {2,-11} {3,5}ms' -f $c.status, ($c.apim ? $c.apim : '-'), ($c.backend ? $c.backend : '-'), $c.ms
        if ($c.err) { $call += " $($c.err)" }
        $color = if ($c.status -ne 200) { 'Red' } elseif ($c.apim -like 'East*') { 'Green' } elseif ($c.apim -like 'Central*') { 'Yellow' } else { 'Gray' }
    }

    $line = "{0:HH:mm:ss}  {1}  | {2}" -f $now, $call, $state
    if ($probe) { $line += " | $probe" }
    Write-Host $line -ForegroundColor $color
    Start-Sleep -Seconds $IntervalSeconds
}
