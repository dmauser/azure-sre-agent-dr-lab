# -----------------------------------------------------------------------------
# Azure Monitor Workbook "DR Lab - Regional Failover": the native portal view of
# the lab. Who is serving traffic now (internal and internet path), serving region
# over time, failover timeline with RTO per incident, APIM / Front Door / App
# Gateway / Container Apps per region, dr-lab-* alerts, Chaos executions and the
# activity log (DNS record writes, Front Door origin changes).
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
  })
}

resource "azurerm_application_insights_workbook" "dr_lab" {
  # Workbook names must be GUIDs; derive a stable one from the lab suffix.
  name                = uuidv5("url", "${local.workbook_repo_url}/workbook/${var.prefix}-${local.s}")
  resource_group_name = azurerm_resource_group.global.name
  location            = azurerm_resource_group.global.location
  display_name        = "DR Lab — Regional Failover (${var.prefix}-${local.s})"
  description         = "Who serves traffic (internal/internet), failover timeline and RTO, regional APIM/Front Door/App Gateway health, dr-lab-* alerts and control-plane changes."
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
