# -----------------------------------------------------------------------------
# Internet ingress, regional tier: one Application Gateway per region.
#
# APIM is in INTERNAL VNet mode (no public endpoint), so the internet needs a
# public, regional front door into each private gateway. App Gateway:
#   - listens on HTTP 80 (only Front Door may reach it - see nsg-*-agw)
#   - re-encrypts to the APIM private IP on 443 with Host: api.contoso.internal
#   - trusts the lab's self-signed gateway certificate
#   - probes APIM's /health/deep (gateway + regional orders-api backend), which
#     Front Door also probes through it -> regional health flows up to the
#     global tier.
#
# Production: HTTPS listener with a public certificate and WAF_v2. The lab
# checks X-Azure-FDID in the orders-api APIM policy (see apim.tf) so only THIS
# Front Door profile is accepted through the App Gateway.
# -----------------------------------------------------------------------------

locals {
  agw_regions = var.deploy_internet_ingress ? local.regions : {}
}

resource "azurerm_public_ip" "agw" {
  for_each            = local.agw_regions
  name                = "pip-${var.prefix}-agw-${each.value.short}"
  location            = each.value.location
  resource_group_name = azurerm_resource_group.region[each.key].name
  allocation_method   = "Static"
  sku                 = "Standard"
  domain_name_label   = "agw-${var.prefix}-${each.value.short}-${local.s}"
  # No zones pinned: Standard public IPs in AZ regions are zone-redundant by platform default.
  zones = []
  tags  = local.common_tags

  # Some tenants stamp FirstPartyUsage ip_tags via policy; ignoring avoids a forced replacement.
  lifecycle {
    ignore_changes = [ip_tags]
  }
}

resource "azurerm_web_application_firewall_policy" "agw" {
  for_each            = var.agw_sku == "WAF_v2" ? local.agw_regions : {}
  name                = "wafp-${var.prefix}-${each.value.short}"
  location            = each.value.location
  resource_group_name = azurerm_resource_group.region[each.key].name
  tags                = local.common_tags

  policy_settings {
    enabled = true
    mode    = "Detection"
  }

  managed_rules {
    managed_rule_set {
      type    = "OWASP"
      version = "3.2"
    }
  }
}

resource "azurerm_application_gateway" "region" {
  for_each            = local.agw_regions
  name                = "agw-${var.prefix}-${each.value.short}"
  location            = each.value.location
  resource_group_name = azurerm_resource_group.region[each.key].name
  firewall_policy_id  = var.agw_sku == "WAF_v2" ? azurerm_web_application_firewall_policy.agw[each.key].id : null
  # No zones pinned: v2 gateways are zone-redundant by platform default (Microsoft recommends omitting the list).
  zones = []
  tags  = merge(local.common_tags, { regionRole = each.value.role })

  sku {
    name = var.agw_sku
    tier = var.agw_sku
  }

  autoscale_configuration {
    min_capacity = 0
    max_capacity = 2
  }

  gateway_ip_configuration {
    name      = "gwip"
    subnet_id = azurerm_subnet.agw[each.key].id
  }

  frontend_ip_configuration {
    name                 = "public"
    public_ip_address_id = azurerm_public_ip.agw[each.key].id
  }

  frontend_port {
    name = "http"
    port = 80
  }

  trusted_root_certificate {
    name = "lab-gateway-cert"
    data = azurerm_key_vault_certificate.api.certificate_data_base64
  }

  backend_address_pool {
    name         = "apim"
    ip_addresses = [azurerm_api_management.region[each.key].private_ip_addresses[0]]
  }

  probe {
    name                = "apim-status"
    protocol            = "Https"
    host                = var.api_hostname
    path                = "/health/deep"
    interval            = 15
    timeout             = 10
    unhealthy_threshold = 2
    match {
      status_code = ["200"]
    }
  }

  backend_http_settings {
    name                           = "apim-https"
    cookie_based_affinity          = "Disabled"
    port                           = 443
    protocol                       = "Https"
    request_timeout                = 30
    host_name                      = var.api_hostname
    probe_name                     = "apim-status"
    trusted_root_certificate_names = ["lab-gateway-cert"]
  }

  http_listener {
    name                           = "http"
    frontend_ip_configuration_name = "public"
    frontend_port_name             = "http"
    protocol                       = "Http"
  }

  request_routing_rule {
    name                       = "to-apim"
    priority                   = 100
    rule_type                  = "Basic"
    http_listener_name         = "http"
    backend_address_pool_name  = "apim"
    backend_http_settings_name = "apim-https"
  }

  depends_on = [
    azurerm_subnet_network_security_group_association.agw,
    azurerm_api_management_custom_domain.region,
  ]
}

resource "azurerm_monitor_diagnostic_setting" "agw" {
  for_each                       = local.agw_regions
  name                           = "to-law"
  target_resource_id             = azurerm_application_gateway.region[each.key].id
  log_analytics_workspace_id     = azurerm_log_analytics_workspace.lab.id
  log_analytics_destination_type = "Dedicated"

  enabled_log {
    category_group = "allLogs"
  }

  enabled_metric {
    category = "AllMetrics"
  }
}
