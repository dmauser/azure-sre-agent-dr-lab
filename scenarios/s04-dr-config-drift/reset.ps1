#Requires -Version 7.2
<#
.SYNOPSIS
  S04 reset - sets the DR APP_VERSION back to the primary's value.
#>
[CmdletBinding()]
param([switch]$WhatIf)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
$app = if ($o['aca_app_name']) { $o['aca_app_name'] } else { 'orders-api' }
Write-ScenarioBanner -Id 'S04' -Title 'DR configuration drift' -Action 'reset' -Simulates 'Re-sync DR with primary.' -Expected 'Versions match again.'

$primary = Get-AcaEnvValue $o['rg_primary'] $app 'APP_VERSION'
$dr = Get-AcaEnvValue $o['rg_dr'] $app 'APP_VERSION'
if (-not $primary) { throw 'Primary APP_VERSION not found.' }
if ($primary -eq $dr) {
  Set-ScenarioState 'S04' @{ resetAt = (Get-Date).ToUniversalTime().ToString('o') }
  Write-Ok "DR already matches primary ($primary)"
  return
}
if ($WhatIf) { Write-Info "WhatIf: az containerapp update -n $app -g $($o['rg_dr']) --set-env-vars APP_VERSION=$primary"; return }
Invoke-Az @('containerapp', 'update', '-g', $o['rg_dr'], '-n', $app, '--set-env-vars', "APP_VERSION=$primary") | Out-Null
Set-ScenarioState 'S04' @{ resetAt = (Get-Date).ToUniversalTime().ToString('o') }
Write-Ok "DR APP_VERSION $dr -> $primary"
