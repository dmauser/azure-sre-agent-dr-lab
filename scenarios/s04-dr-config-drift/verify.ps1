#Requires -Version 7.2
<#
.SYNOPSIS
  S04 verify - compares APP_VERSION between the primary and DR Container Apps.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\_common\common.ps1"
$o = Get-LabOutputs
$app = if ($o['aca_app_name']) { $o['aca_app_name'] } else { 'orders-api' }
Write-ScenarioBanner -Id 'S04' -Title 'DR configuration drift' -Action 'verify' -Simulates 'Stale DR build.' -Expected 'Drift detected and reported as a failover blocker.'

$primary = Get-AcaEnvValue $o['rg_primary'] $app 'APP_VERSION'
$dr = Get-AcaEnvValue $o['rg_dr'] $app 'APP_VERSION'
[pscustomobject]@{ Region = 'East US 2 (primary)'; APP_VERSION = $primary }, [pscustomobject]@{ Region = 'Central US (DR)'; APP_VERSION = $dr } |
    Format-Table -AutoSize | Out-String | Write-Host
if ($primary -ne $dr) { Write-Ok "Drift present: primary $primary vs DR $dr" } else { Write-Warn2 "No drift: both run $primary" }
