#Requires -Version 7.2
<#
.SYNOPSIS
  S08 reset - deletes the getOrder operation policy (or restores one that existed before inject) and stops the load.
#>
[CmdletBinding()]
param([switch]$KeepLoad, [switch]$KeepAlerts, [switch]$WhatIf)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
Write-ScenarioBanner -Id 'S08' -Title 'APIM throttling misconfiguration (East US 2)' -Action 'reset' -Simulates 'Remove the bad rate limit.' -Expected 'No operation-level policy on getOrder.'
$url = Get-GetOrderPolicyUrl $o
$st = Get-ScenarioState 'S08'
if ($WhatIf) { Write-Info "WhatIf: DELETE $url"; return }
$prior = [string]$st['previousPolicy']
if ($prior -match 'rate-limit-by-key' -and $prior -match 'context\.Request\.IpAddress') { $prior = '' }  # never restore the injected throttle
if ($prior) {
    Invoke-AzRest -Method put -Url $url -Body @{ properties = @{ format = 'rawxml'; value = $prior } } | Out-Null
    Write-Ok 'Restored the getOrder operation policy that existed before inject'
} elseif (Invoke-AzRest -Method get -Url $url -AllowFail) {
    Invoke-AzRest -Method delete -Url $url -Headers @('If-Match=*') -AllowFail | Out-Null
    if (Invoke-AzRest -Method get -Url $url -AllowFail) { throw "getOrder policy still present after delete" }
    Write-Ok 'getOrder operation policy deleted'
} else { Write-Ok 'No getOrder operation policy (already clean)' }
if (-not $KeepLoad) { Stop-VmLoad $o }
if (-not $KeepAlerts) { Close-LabAlerts 'app-lab-orders-throttled-eus2' }  # alertState stays Acknowledged otherwise (see TROUBLESHOOTING)
Set-ScenarioState 'S08' @{ resetAt = (Get-Date).ToUniversalTime().ToString('o') }
