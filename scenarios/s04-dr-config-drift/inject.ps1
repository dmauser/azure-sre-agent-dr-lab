#Requires -Version 7.2
<#
.SYNOPSIS
  S04 inject - DR configuration drift: the DR Container App runs a stale APP_VERSION (0.9.0-stale).
#>
[CmdletBinding()]
param([string]$StaleVersion = '0.9.0-stale', [switch]$WhatIf)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
$app = if ($o['aca_app_name']) { $o['aca_app_name'] } else { 'orders-api' }
Write-ScenarioBanner -Id 'S04' -Title 'DR configuration drift' -Action 'inject' `
    -Simulates 'A hotfix was deployed to East US 2 only; the Central US standby still runs an old build. Failing over now would serve stale code.' `
    -Expected 'When asked for an on-demand DR-readiness check (or during a failover pre-check) sre-dr-cus compares primary vs DR (APP_VERSION / x-app-version), flags the drift as a failover blocker, and proposes re-syncing DR before any cutover.'

$primary = Get-AcaEnvValue $o['rg_primary'] $app 'APP_VERSION'
$dr = Get-AcaEnvValue $o['rg_dr'] $app 'APP_VERSION'
Write-Info "Before: primary APP_VERSION=$primary, DR APP_VERSION=$dr"
if ($WhatIf) { Write-Info "WhatIf: az containerapp update -n $app -g $($o['rg_dr']) --set-env-vars APP_VERSION=$StaleVersion"; return }
Invoke-Az @('containerapp', 'update', '-g', $o['rg_dr'], '-n', $app, '--set-env-vars', "APP_VERSION=$StaleVersion") | Out-Null
Set-ScenarioState 'S04' @{ previousDrVersion = $dr; primaryVersion = $primary; staleVersion = $StaleVersion; injectedAt = (Get-Date).ToUniversalTime().ToString('o') }
Write-Ok "DR APP_VERSION set to $StaleVersion (new revision created)."
