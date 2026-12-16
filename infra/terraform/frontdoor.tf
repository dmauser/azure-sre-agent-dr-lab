# -----------------------------------------------------------------------------
# Internet ingress, global tier: Azure Front Door Standard.
#
# One origin group, two origins (the regional App Gateways) with PRIORITY
# routing: East US 2 = 1, Central US = 2. Front Door probes both every 15 s on
# /health/deep (APIM + the regional orders-api backend); when the primary path
# fails it shifts traffic to Central US by itself - the SRE Agent's job on this
# path is to verify, correlate and report, not to act.
#
# Failback is automatic too: once agw-eus2 probes healthy, Front Door returns
# traffic (about 1 min in rehearsal; the 10-minute restore delay below did not
# hold it back). The runbook does not toggle origins: enable/disable is a config
# change that can take up to 15 min to propagate. failover.ps1 -ForceFrontDoor
# is an opt-in manual pin (disables agw-eus2); failback.ps1 re-enables it if
# Disabled. `enabled` is in ignore_changes so `terraform apply` does not undo it.
# -----------------------------------------------------------------------------

resource "azurerm_cdn_frontdoor_profile" "lab" {
  count                    = var.deploy_internet_ingress ? 1 : 0
  name                     = "afd-${var.prefix}-${local.s}"
  resource_group_name      = azurerm_resource_group.global.name
  sku_name                 = var.frontdoor_sku
  response_timeout_seconds = 60
  tags                     = local.common_tags
}

resource "azurerm_cdn_frontdoor_endpoint" "api" {
  count                    = var.deploy_internet_ingress ? 1 : 0
  name                     = "api-${var.prefix}-${local.s}"
  cdn_frontdoor_profile_id = azurerm_cdn_frontdoor_profile.lab[0].id
  tags                     = local.common_tags
}

resource "azurerm_cdn_frontdoor_origin_group" "apim" {
  count                                                     = var.deploy_internet_ingress ? 1 : 0
  name                                                      = "og-apim"
  cdn_frontdoor_profile_id                                  = azurerm_cdn_frontdoor_profile.lab[0].id
  session_affinity_enabled                                  = false
  restore_traffic_time_to_healed_or_new_endpoint_in_minutes = 10

  load_balancing {
    sample_size                        = 4
    successful_samples_required        = 2
    additional_latency_in_milliseconds = 0
  }

  health_probe {
    protocol            = "Http"
    path                = "/health/deep"
    request_type        = "GET"
    interval_in_seconds = 15
  }
}

resource "azurerm_cdn_frontdoor_origin" "agw" {
  for_each                       = local.agw_regions
  name                           = "agw-${each.value.short}"
  cdn_frontdoor_origin_group_id  = azurerm_cdn_frontdoor_origin_group.apim[0].id
  enabled                        = true
  host_name                      = azurerm_public_ip.agw[each.key].fqdn
  origin_host_header             = azurerm_public_ip.agw[each.key].fqdn
  http_port                      = 80
  https_port                     = 443
  priority                       = each.key == "primary" ? 1 : 2
  weight                         = 1000
  certificate_name_check_enabled = false

  depends_on = [azurerm_application_gateway.region]

  lifecycle {
    ignore_changes = [enabled]
  }
}

resource "azurerm_cdn_frontdoor_route" "api" {
  count                         = var.deploy_internet_ingress ? 1 : 0
  name                          = "api"
  cdn_frontdoor_endpoint_id     = azurerm_cdn_frontdoor_endpoint.api[0].id
  cdn_frontdoor_origin_group_id = azurerm_cdn_frontdoor_origin_group.apim[0].id
  cdn_frontdoor_origin_ids      = [for o in azurerm_cdn_frontdoor_origin.agw : o.id]
  supported_protocols           = ["Http", "Https"]
  patterns_to_match             = ["/*"]
  forwarding_protocol           = "HttpOnly"
  https_redirect_enabled        = true
  link_to_default_domain        = true
}

# Access + health probe logs for the SRE agents (AzureDiagnostics table).
resource "azurerm_monitor_diagnostic_setting" "afd" {
  count                      = var.deploy_internet_ingress ? 1 : 0
  name                       = "to-law"
  target_resource_id         = azurerm_cdn_frontdoor_profile.lab[0].id
  log_analytics_workspace_id = azurerm_log_analytics_workspace.lab.id

  enabled_log {
    category_group = "allLogs"
  }

  enabled_metric {
    category = "AllMetrics"
  }
}
