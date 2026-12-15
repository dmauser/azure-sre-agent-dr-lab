#Requires -Version 7.2
<#
.SYNOPSIS
  Grants (or revokes with -Remove) the least-privilege write roles the SRE agents need to remediate.

.DESCRIPTION
  Terraform gives both agents' user-assigned managed identities read access only (Reader / Log Analytics Reader /
  Monitoring Reader). This script adds the write roles needed to execute the failover runbook after approval:

    Role                                    Scope                                  sre-ops-eus2  sre-dr-cus
    Private DNS Zone Contributor            private DNS zone (contoso.internal)         x            x
    API Management Service Contributor      DR APIM instance                            x            x
    Contributor                             DR Container App                            x            x
    Contributor                             primary Container App                       x
    CDN Profile Contributor                 Front Door profile                                       x

  No network (peering / NSG) write access is granted on purpose: the agents must not "fix" the injected
  faults by changing network plumbing; they fail over instead.

  "After approval" depends on the global 'ask' tool access policy that configure-sre-agent.ps1 sets on
  RunAzCliWriteCommands / RunKubectlWriteCommand (-WriteApproval Ask, the default). Review mode alone did not
  pause the ops subagent's az writes; without the policy these roles let it fix S06/S07/S08 unattended.

.EXAMPLE
  ./scripts/enable-sre-remediation.ps1
.EXAMPLE
  ./scripts/enable-sre-remediation.ps1 -Remove
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$Remove
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\common.ps1"
. "$PSScriptRoot\lib\runbook.ps1"
$o = Get-TfOutputs
$app = if ($o['aca_app_name']) { $o['aca_app_name'] } else { 'orders-api' }

$scopeDns = Get-LabResourceId $o['rg_global'] 'Microsoft.Network/privateDnsZones' (Get-ZoneName $o)
$scopeDrApim = Get-LabResourceId $o['rg_dr'] 'Microsoft.ApiManagement/service' $o['apim_dr_name']
$scopeDrApp = Get-LabResourceId $o['rg_dr'] 'Microsoft.App/containerApps' $app
$scopePrimaryApp = Get-LabResourceId $o['rg_primary'] 'Microsoft.App/containerApps' $app
$scopeAfd = if ($o['frontdoor_profile_name']) { Get-LabResourceId (Get-AfdResourceGroup $o) 'Microsoft.Cdn/profiles' $o['frontdoor_profile_name'] } else { $null }

$common = @(
    @{ role = 'Private DNS Zone Contributor'; scope = $scopeDns },
    @{ role = 'API Management Service Contributor'; scope = $scopeDrApim },
    @{ role = 'Contributor'; scope = $scopeDrApp }
)
$agents = @(
    @{ name = $o['sre_ops_agent_name']; principal = $o['sre_ops_principal_id']; roles = $common + @(@{ role = 'Contributor'; scope = $scopePrimaryApp }) },
    @{ name = $o['sre_dr_agent_name']; principal = $o['sre_dr_principal_id']; roles = $common + $(if ($scopeAfd) { @(@{ role = 'CDN Profile Contributor'; scope = $scopeAfd }) } else { @() }) }
)

Write-Step "$(if ($Remove) { 'Revoking' } else { 'Granting' }) SRE agent remediation roles"
$done = 0
foreach ($a in $agents) {
    if (-not $a.principal) { Write-Warn2 "Agent $(if ($a.name) { $a.name } else { '(not deployed)' }) has no principal id output; skipping"; continue }
    Write-Info "$($a.name) (UAMI principal $($a.principal))"
    foreach ($r in $a.roles) {
        $short = $r.scope.Split('/')[-2..-1] -join '/'
        $existing = @(Invoke-Az @('role', 'assignment', 'list', '--assignee', $a.principal, '--role', $r.role, '--scope', $r.scope, '--query', '[].id') -AllowFail)
        if ($Remove) {
            if (-not $existing.Count) { Write-Ok "  - $($r.role) on $short (not assigned)"; continue }
            if ($PSCmdlet.ShouldProcess("$($a.name): $($r.role) on $short", 'Remove role assignment')) {
                Invoke-Az @('role', 'assignment', 'delete', '--assignee', $a.principal, '--role', $r.role, '--scope', $r.scope) -Raw | Out-Null
                Write-Ok "  - $($r.role) on $short removed"; $done++
            }
        } else {
            if ($existing.Count) { Write-Ok "  + $($r.role) on $short (already assigned)"; continue }
            if ($PSCmdlet.ShouldProcess("$($a.name): $($r.role) on $short", 'Create role assignment')) {
                Invoke-Az @('role', 'assignment', 'create', '--assignee-object-id', $a.principal, '--assignee-principal-type', 'ServicePrincipal',
                    '--role', $r.role, '--scope', $r.scope) | Out-Null
                Write-Ok "  + $($r.role) on $short"; $done++
            }
        }
    }
}
Update-LabState @{ sreRemediationEnabled = (-not $Remove) } | Out-Null
Write-Ok "$done change(s). Role assignments can take a few minutes to propagate to the agents."
