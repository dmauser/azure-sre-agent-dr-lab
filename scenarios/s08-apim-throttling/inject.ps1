#Requires -Version 7.2
<#
.SYNOPSIS
  S08 inject - APIM throttling misconfiguration in East US 2: an operation-level policy on getOrder
  limits each caller to 5 calls / 60 s, so APIM answers HTTP 429 without ever calling the backend.
  The policy is deliberately NOT managed by Terraform (it plays an out-of-band portal change).
#>
[CmdletBinding()]
param([int]$Calls = 5, [int]$RenewalSeconds = 60, [int]$LoadMinutes = 30, [switch]$NoLoad, [switch]$WhatIf)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
Write-ScenarioBanner -Id 'S08' -Title 'APIM throttling misconfiguration (East US 2)' -Action 'inject' `
    -Simulates "Someone added rate-limit-by-key ($Calls calls / $RenewalSeconds s per caller IP) to getOrder in the East US 2 APIM. Consumers get 429; the backend is idle." `
    -Expected 'app-lab-orders-throttled-eus2 fires -> sre-ops-eus2 sees 429s with no backend time in the gateway logs, finds the operation-level policy, and proposes removing it (or raising the limit). The DR APIM is unaffected; no failover.'

$url = Get-GetOrderPolicyUrl $o
$prev = Invoke-AzRest -Method get -Url $url -AllowFail
$policy = "<policies><inbound><base /><rate-limit-by-key calls=`"$Calls`" renewal-period=`"$RenewalSeconds`" counter-key=`"@(context.Request.IpAddress)`" /></inbound><backend><base /></backend><outbound><base /></outbound><on-error><base /></on-error></policies>"
if ($WhatIf) { Write-Info "WhatIf: PUT $url`n$policy"; return }
Test-ApprovalGate $o | Out-Null
Test-AlertRearmed 'app-lab-orders-throttled-eus2' | Out-Null
$st = Get-ScenarioState 'S08'
$prevValue = if ($prev) { [string]$prev['properties']['value'] } else { '' }
# A policy that already carries this scenario's rate limit is a leftover of an earlier (possibly failed) inject,
# not a customer baseline - never save it as the policy to restore.
if ($prevValue -match 'rate-limit-by-key' -and $prevValue -match 'context\.Request\.IpAddress') { $prevValue = '' }
$saved = if ($st['previousPolicy'] -and -not $st['resetAt']) { $st['previousPolicy'] } else { $prevValue }
Set-ScenarioState 'S08' @{ previousPolicy = $saved; calls = $Calls; injectedAt = (Get-Date).ToUniversalTime().ToString('o') }
Invoke-AzRest -Method put -Url $url -Body @{ properties = @{ format = 'rawxml'; value = $policy } } | Out-Null
Write-Ok "Operation policy on orders-api/getOrder ($($o['apim_primary_name'])): rate-limit-by-key $Calls/$RenewalSeconds s"
if (-not $NoLoad) { Start-VmLoad $o -Minutes $LoadMinutes }
Write-Info 'Expect app-lab-orders-throttled-eus2 in ~5-12 min.'
