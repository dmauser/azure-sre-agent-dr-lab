# -----------------------------------------------------------------------------
# Azure Monitor Workbook "DR Lab - Regional Failover": the native portal view of
# the lab. Who is serving traffic now (internal and internet path), serving region
# over time, failover timeline with RTO per incident, APIM / Front Door / App
# Gateway / Container Apps per region, dr-lab-* alerts, Chaos executions and the
# activity log (DNS record writes, Front Door origin changes), plus the in-region
# health of the Orders API (S06-S09: 5xx, p95 total vs backend, 429, revisions,
# replicas/restarts, app-lab-* alerts, zone posture) and the application identity
# of the orders-client app registration (S10: client-app probe success, failures
# by AuthStage/AADSTS code, Key Vault secret expiry, app-lab-client-* alerts).
#
# Content: files/workbook.json (templatefile). Portal edits are overwritten by the
# next apply; change the template instead. Guide: docs/WORKBOOK.md.
# -----------------------------------------------------------------------------

data "azurerm_location" "workbook" {
  for_each = local.regions
  location = each.value.location
}

locals {
  workbook_repo_url = "https://github.com/dmauser/azure-sre-agent-dr-lab"

  workbook_json = templatefile("${path.module}/files/workbook.json", {
    workspace_id        = azurerm_log_analytics_workspace.lab.id
    law_name            = azurerm_log_analytics_workspace.lab.name
    subscription_id     = var.subscription_id
    rg_global           = azurerm_resource_group.global.name
    rg_primary          = azurerm_resource_group.region["primary"].name
    rg_dr               = azurerm_resource_group.region["dr"].name
    primary_region_name = data.azurerm_location.workbook["primary"].display_name
    dr_region_name      = data.azurerm_location.workbook["dr"].display_name
    primary_ip          = azurerm_api_management.region["primary"].private_ip_addresses[0]
    dr_ip               = azurerm_api_management.region["dr"].private_ip_addresses[0]
    api_hostname        = var.api_hostname
    afd_profile         = var.deploy_internet_ingress ? azurerm_cdn_frontdoor_profile.lab[0].name : "(internet ingress not deployed)"
    chaos_experiment    = local.chaos_enabled ? azapi_resource.chaos_experiment[0].name : "(chaos not deployed)"
    aca_env_primary     = split(".", azurerm_container_app_environment.region["primary"].default_domain)[0]
    aca_env_dr          = split(".", azurerm_container_app_environment.region["dr"].default_domain)[0]
    alert_prefix        = local.alert_prefix
    repo_url            = local.workbook_repo_url
    # Section 6 (in-region health, S06-S09)
    app_alert_prefix  = local.app_alert_prefix
    primary_short     = local.regions["primary"].short
    dr_short          = local.regions["dr"].short
    agw_ranges        = join(", ", [for k in ["primary", "dr"] : "'${local.regions[k].agw_subnet}'"])
    onprem_cidr       = local.onprem_cidr
    orders_primary_id = azurerm_container_app.orders["primary"].id
    orders_dr_id      = azurerm_container_app.orders["dr"].id
    # Section 7 (application identity, S10). Vault name only: referencing the
    # azuread_* resources would drag Graph reads into targeted workbook applies.
    key_vault_name = azurerm_key_vault.lab.name
  })
}

resource "azurerm_application_insights_workbook" "dr_lab" {
  # Workbook names must be GUIDs; derive a stable one from the lab suffix.
  name                = uuidv5("url", "${local.workbook_repo_url}/workbook/${var.prefix}-${local.s}")
  resource_group_name = azurerm_resource_group.global.name
  location            = azurerm_resource_group.global.location
  display_name        = "DR Lab — Regional Failover (${var.prefix}-${local.s})"
  description         = "Who serves traffic (internal/internet), failover timeline and RTO, regional APIM/Front Door/App Gateway health, dr-lab-* alerts, control-plane changes, in-region Orders API health (app-lab-* alerts, zone posture) and application identity (client-app probe, Key Vault secret expiry)."
  category            = "workbook"
  source_id           = lower(azurerm_log_analytics_workspace.lab.id)
  data_json           = local.workbook_json
  tags                = local.common_tags
}

output "workbook_id" { value = azurerm_application_insights_workbook.dr_lab.id }
output "workbook_name" { value = azurerm_application_insights_workbook.dr_lab.display_name }
output "workbook_url" {
  description = "Azure portal deep link to the DR Lab workbook."
  value       = "https://portal.azure.com/#@${local.tenant_id}/resource${azurerm_application_insights_workbook.dr_lab.id}/workbook"
}
