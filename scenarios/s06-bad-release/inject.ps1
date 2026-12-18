#Requires -Version 7.2
<#
.SYNOPSIS
  S06 inject - bad release in East US 2: orders-api 1.4.0 fails ~40% of GET /orders/{id} with HTTP 500.
  In-region incident owned by the ops agent (sre-ops-eus2). The region stays healthy (/healthz is
  unaffected), so Front Door and the DR alerts stay green and there is NO failover.
#>
[CmdletBinding()]
param([string]$BadVersion = '1.4.0', [double]$ErrorRate = 0.4, [int]$LoadMinutes = 30, [switch]$NoLoad, [switch]$WhatIf)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
$app = if ($o['aca_app_name']) { $o['aca_app_name'] } else { 'orders-api' }
Write-ScenarioBanner -Id 'S06' -Title 'Bad release (East US 2)' -Action 'inject' `
    -Simulates "Release $BadVersion of orders-api ships a null-reference bug: ~$([int]($ErrorRate*100))% of GET /orders/{id} return HTTP 500. Health checks stay green." `
    -Expected 'app-lab-orders-5xx-eus2 fires -> sre-ops-eus2 correlates the 500s with the new revision (gateway logs + console logs), proposes rolling back to the previous version. No failover; the DR agent stays out.'

$prevVersion = Get-AcaEnvValue $o['rg_primary'] $app 'APP_VERSION'
$prevRevision = (Invoke-Az @('containerapp', 'show', '-g', $o['rg_primary'], '-n', $app, '--query', 'properties.latestRevisionName', '-o', 'tsv') -Raw).Trim()
Write-Info "Before: APP_VERSION=$prevVersion, revision=$prevRevision"
if ($WhatIf) { Write-Info "WhatIf: az containerapp update -n $app -g $($o['rg_primary']) --set-env-vars APP_VERSION=$BadVersion FAULT_ERROR_RATE=$ErrorRate"; return }
Test-ApprovalGate $o | Out-Null
Test-AlertRearmed 'app-lab-orders-5xx-eus2' | Out-Null
$existing = Get-ScenarioState 'S06'
if ($existing['previousVersion'] -and -not $existing['resetAt']) { $prevVersion = $existing['previousVersion']; $prevRevision = $existing['previousRevision'] }
Set-ScenarioState 'S06' @{ previousVersion = $prevVersion; previousRevision = $prevRevision; badVersion = $BadVersion; injectedAt = (Get-Date).ToUniversalTime().ToString('o') }
# Start the revision update without waiting and start the load meanwhile (two ~30-60 s operations in parallel).
$updatingFrom = Start-AcaEnvUpdate $o $app @("APP_VERSION=$BadVersion", "FAULT_ERROR_RATE=$ErrorRate")
if (-not $NoLoad) { Start-VmLoad $o -Minutes $LoadMinutes }
if ($updatingFrom) { Wait-AcaRevisionReady $o['rg_primary'] $app $updatingFrom | Out-Null }
Write-Ok "Primary orders-api now runs $BadVersion with FAULT_ERROR_RATE=$ErrorRate (new revision)"
Write-Info 'Expect app-lab-orders-5xx-eus2 in ~5-12 min (gateway-log ingestion + 5 min evaluation). Then watch sre-ops-eus2.'
