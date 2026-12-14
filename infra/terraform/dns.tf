# -----------------------------------------------------------------------------
# Private DNS for the API hostname (the INTERNAL failover switch).
#
#   api.contoso.internal      A  (TTL 30) -> active region's APIM private IP
#   api-eus2 / api-cus        A           -> each regional gateway (direct tests)
#
# The zone is global (survives a regional outage) and is linked to both regional
# VNets. On-premises resolves it through a DNS Private Resolver inbound endpoint
# in EACH region (conditional forwarder to both), so DNS survives losing a region.
# The failover runbook only UPDATES the A record; it never deletes it.
# -----------------------------------------------------------------------------

resource "azurerm_private_dns_zone" "api" {
  name                = local.zone_name
  resource_group_name = azurerm_resource_group.global.name
  tags                = local.common_tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "api" {
  for_each              = local.regions
  name                  = "link-${each.value.short}"
  resource_group_name   = azurerm_resource_group.global.name
  private_dns_zone_name = azurerm_private_dns_zone.api.name
  virtual_network_id    = azurerm_virtual_network.region[each.key].id
  tags                  = local.common_tags
}

resource "azurerm_private_dns_a_record" "api" {
  name                = local.api_label
  zone_name           = azurerm_private_dns_zone.api.name
  resource_group_name = azurerm_resource_group.global.name
  ttl                 = 30
  records             = [azurerm_api_management.region["primary"].private_ip_addresses[0]]
  tags                = local.common_tags

  lifecycle {
    # Owned by the failover/failback runbook after the first deployment.
    ignore_changes = [records]
  }
}

resource "azurerm_private_dns_a_record" "api_regional" {
  for_each            = local.regions
  name                = "${local.api_label}-${each.value.short}"
  zone_name           = azurerm_private_dns_zone.api.name
  resource_group_name = azurerm_resource_group.global.name
  ttl                 = 300
  records             = [azurerm_api_management.region[each.key].private_ip_addresses[0]]
  tags                = local.common_tags
}

resource "azurerm_private_dns_resolver" "region" {
  for_each            = local.regions
  name                = "dnspr-${var.prefix}-${each.value.short}"
  location            = each.value.location
  resource_group_name = azurerm_resource_group.region[each.key].name
  virtual_network_id  = azurerm_virtual_network.region[each.key].id
  tags                = local.common_tags
}

resource "azurerm_private_dns_resolver_inbound_endpoint" "region" {
  for_each                = local.regions
  name                    = "inbound"
  private_dns_resolver_id = azurerm_private_dns_resolver.region[each.key].id
  location                = each.value.location
  tags                    = local.common_tags

  ip_configurations {
    subnet_id                    = azurerm_subnet.dns_inbound[each.key].id
    private_ip_allocation_method = "Dynamic"
  }
}

locals {
  resolver_ips = { for k, v in azurerm_private_dns_resolver_inbound_endpoint.region : k => v.ip_configurations[0].private_ip_address }
}
