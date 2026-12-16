#Requires -Version 7.2
<#
.SYNOPSIS
  Returns the lab to its baseline: all scenarios reset, failed back to East US 2, faults removed.

.DESCRIPTION
  1. Runs every scenarios\sNN-*\reset.ps1 (S01-S10) (errors are reported, not fatal).
  2. Runs scripts\failback.ps1 (DNS -> primary, primary Front Door origin enabled, DR min replicas 0).
  3. Enforces the baseline even if a scenario reset was skipped:
       - DR APP_VERSION = primary APP_VERSION
       - on-prem <-> primary peerings allow virtual network access
       - fault NSG rules removed (chaos-deny-apim-clients on the primary APIM NSG, s05-deny-frontdoor on the primary AGW NSG)
       - any running Chaos experiment cancelled
       - no FAULT_* env vars on the primary orders-api (S06/S07) and the on-prem load generator stopped (once)
  4. Closes every open app-lab-* and dr-lab-* alert (alertState -> Closed) so the next run starts clean.
     The alert condition (Fired/Resolved) is system-owned and auto-resolves ~20-30 min after the fault is gone.

.EXAMPLE
  ./scripts/reset-lab.ps1
#>
[CmdletBinding()]
param(
    # Skip running the failback runbook.
    [switch]$SkipFailback
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\scenarios\_common\common.ps1"
$o = Get-LabOutputs
$repoRoot = Split-Path $PSScriptRoot -Parent
$errors = [System.Collections.Generic.List[string]]::new()

Write-Step 'Resetting scenarios'
# Per-scenario resets that support it skip the slow shared steps (VM run-command to stop the load, alert closing);
# they run ONCE below instead of once per scenario.
foreach ($reset in Get-ChildItem (Join-Path $repoRoot 'scenarios') -Directory | Where-Object Name -Match '^s\d{2}-' | Sort-Object Name | ForEach-Object { Join-Path $_.FullName 'reset.ps1' } | Where-Object { Test-Path $_ }) {
    $name = Split-Path (Split-Path $reset -Parent) -Leaf
    Write-Info "-> $name"
    $p = (Get-Command $reset).Parameters
    $rArgs = @{}
    if ($p.ContainsKey('KeepLoad')) { $rArgs['KeepLoad'] = $true }
    if ($p.ContainsKey('KeepAlerts')) { $rArgs['KeepAlerts'] = $true }
    try { & $reset @rArgs } catch { $errors.Add("${name}: $($_.Exception.Message)"); Write-Warn2 "$name reset failed: $($_.Exception.Message)" }
}

Write-Step 'Baseline enforcement'
try { Stop-ChaosExperiment $o['chaos_experiment_id'] } catch { $errors.Add("chaos: $($_.Exception.Message)"); Write-Warn2 $_.Exception.Message }
try {
    Remove-NsgRuleIfExists $o['rg_primary'] $o['apim_primary_nsg'] $script:ChaosRuleName
    if ($o['agw_primary_nsg']) { Remove-NsgRuleIfExists $o['rg_primary'] $o['agw_primary_nsg'] $script:FrontDoorDenyRuleName }
} catch { $errors.Add("nsg: $($_.Exception.Message)"); Write-Warn2 $_.Exception.Message }
try { Set-PeeringAccess $o $true } catch { $errors.Add("peering: $($_.Exception.Message)"); Write-Warn2 $_.Exception.Message }
try {
    $app = if ($o['aca_app_name']) { $o['aca_app_name'] } else { 'orders-api' }
    $pv = Get-AcaEnvValue $o['rg_primary'] $app 'APP_VERSION'
    $dv = Get-AcaEnvValue $o['rg_dr'] $app 'APP_VERSION'
    if ($pv -and $pv -ne $dv) {
        Invoke-Az @('containerapp', 'update', '-g', $o['rg_dr'], '-n', $app, '--set-env-vars', "APP_VERSION=$pv") | Out-Null
        Write-Ok "DR APP_VERSION $dv -> $pv"
    } else { Write-Ok "DR APP_VERSION matches primary ($pv)" }
} catch { $errors.Add("app version: $($_.Exception.Message)"); Write-Warn2 $_.Exception.Message }
try { Reset-AcaFaults $o $app | Out-Null } catch { $errors.Add("faults: $($_.Exception.Message)"); Write-Warn2 $_.Exception.Message }
try { Stop-VmLoad $o } catch { $errors.Add("load: $($_.Exception.Message)"); Write-Warn2 $_.Exception.Message }

if (-not $SkipFailback) {
    Write-Step 'Failback'
    try { & (Join-Path $PSScriptRoot 'failback.ps1') -Force -Confirm:$false } catch { $errors.Add("failback: $($_.Exception.Message)"); Write-Warn2 $_.Exception.Message }
}

# Close every open lab alert (alertState is a workflow field nothing closes automatically). Regional dr-lab-* alerts
# are closed only here, after failback: the scenario resets leave them open for the DR agent to propose failback.
Write-Step 'Closing open lab alerts'
try {
    $all = @(Get-LabAlerts '1d')
    foreach ($prefix in 'app-lab-', 'dr-lab-') {
        if ($SkipFailback -and $prefix -eq 'dr-lab-') { Write-Info 'dr-lab-* alerts left open (-SkipFailback).'; continue }
        $open = @(Get-FiredAlerts $prefix -From $all | Where-Object { $_.State -ne 'Closed' })
        if ($open.Count) { Close-LabAlerts $prefix } else { Write-Ok "No open $prefix* alerts" }
    }
} catch { $errors.Add("alerts: $($_.Exception.Message)"); Write-Warn2 $_.Exception.Message }

if ($errors.Count) { Write-Warn2 "Reset finished with $($errors.Count) issue(s):"; $errors | ForEach-Object { Write-Warn2 "  $_" }; exit 1 }
Write-Ok 'Lab reset to baseline. Run ./scripts/validate.ps1 to confirm.'
