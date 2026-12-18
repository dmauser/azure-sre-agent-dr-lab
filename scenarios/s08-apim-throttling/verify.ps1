#Requires -Version 7.2
<#
.SYNOPSIS
  S08 verify - shows the getOrder operation policy, the 429 mix in the East US 2 gateway logs, alerts, DR side quiet.
#>
[CmdletBinding()]
param([int]$Minutes = 15, [switch]$CheckLoad)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
$p = Invoke-AzRest -Method get -Url (Get-GetOrderPolicyUrl $o) -AllowFail
if (-not $p) { Write-Ok 'No getOrder operation policy (baseline)' }
elseif ([string]$p['properties']['value'] -notmatch 'rate-limit|quota') {
    # An agent may neutralise the policy (<base/> only) instead of deleting it - functionally the baseline.
    Write-Ok 'getOrder operation policy has no rate-limit/quota (<base/> only - equivalent to baseline)'
}
else { Write-Warn2 "getOrder operation policy present: $([string]$p['properties']['value'] -replace '\s+', ' ')" }
Show-InRegionStatus -Outputs $o -Id 'S08' -Title 'APIM throttling misconfiguration (East US 2)' -Minutes $Minutes -EnvNames @('APP_VERSION') -AlertPrefix 'app-lab-orders-throttled-eus2' -CheckLoad:$CheckLoad
