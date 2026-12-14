# -----------------------------------------------------------------------------
# Networking: one hub-less VNet per Azure region, plus a VNet that stands in
# for the on-premises datacenter (peered to both regions, as ExpressRoute or
# VPN would be in production).
#
# Out-of-band changes made by the scenarios are deliberately ignored here:
#   - NSG rules are separate resources, so Chaos Studio / script deny rules on
#     the APIM NSG are not removed by the next `terraform apply`.
#   - Peering access (S05 cuts on-prem <-> primary) is in ignore_changes.
# -----------------------------------------------------------------------------

resource "azurerm_virtual_network" "region" {
  for_each            = local.regions
  name                = "vnet-${var.prefix}-${each.value.short}"
  location            = each.value.location
  resource_group_name = azurerm_resource_group.region[each.key].name
  address_space       = [each.value.cidr]
  tags                = local.common_tags
}

resource "azurerm_subnet" "apim" {
  for_each                        = local.regions
  name                            = "snet-apim"
  resource_group_name             = azurerm_resource_group.region[each.key].name
  virtual_network_name            = azurerm_virtual_network.region[each.key].name
  address_prefixes                = [each.value.apim_subnet]
  default_outbound_access_enabled = true
}

resource "azurerm_subnet" "aca" {
  for_each                        = local.regions
  name                            = "snet-aca"
  resource_group_name             = azurerm_resource_group.region[each.key].name
  virtual_network_name            = azurerm_virtual_network.region[each.key].name
  address_prefixes                = [each.value.aca_subnet]
  default_outbound_access_enabled = true
  delegation {
    name = "aca"
    service_delegation {
      name    = "Microsoft.App/environments"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

resource "azurerm_subnet" "dns_inbound" {
  for_each                        = local.regions
  name                            = "snet-dns-inbound"
  resource_group_name             = azurerm_resource_group.region[each.key].name
  virtual_network_name            = azurerm_virtual_network.region[each.key].name
  address_prefixes                = [each.value.dns_subnet]
  default_outbound_access_enabled = true
  delegation {
    name = "dnsresolver"
    service_delegation {
      name    = "Microsoft.Network/dnsResolvers"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

# Reserved for SRE Agent VNet integration (portal step, see docs/AZURE-SRE-AGENT-SETUP.md).
resource "azurerm_subnet" "sre_agent" {
  name                            = "snet-sre-agent"
  resource_group_name             = azurerm_resource_group.region["dr"].name
  virtual_network_name            = azurerm_virtual_network.region["dr"].name
  address_prefixes                = [local.sre_agent_subnet]
  default_outbound_access_enabled = true
  delegation {
    name = "sre-agent"
    service_delegation {
      name    = "Microsoft.App/environments"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

# --- APIM (stv2, internal VNet mode) NSG ---------------------------------------
resource "azurerm_network_security_group" "apim" {
  for_each            = local.regions
  name                = "nsg-${var.prefix}-apim-${each.value.short}"
  location            = each.value.location
  resource_group_name = azurerm_resource_group.region[each.key].name
  tags                = local.common_tags
}

resource "azurerm_network_security_rule" "apim_mgmt" {
  for_each                    = local.regions
  name                        = "allow-apim-management"
  priority                    = 200
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "3443"
  source_address_prefix       = "ApiManagement"
  destination_address_prefix  = "VirtualNetwork"
  resource_group_name         = azurerm_resource_group.region[each.key].name
  network_security_group_name = azurerm_network_security_group.apim[each.key].name
}

resource "azurerm_network_security_rule" "apim_lb" {
  for_each                    = local.regions
  name                        = "allow-azure-lb"
  priority                    = 210
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "6390"
  source_address_prefix       = "AzureLoadBalancer"
  destination_address_prefix  = "VirtualNetwork"
  resource_group_name         = azurerm_resource_group.region[each.key].name
  network_security_group_name = azurerm_network_security_group.apim[each.key].name
}

resource "azurerm_network_security_rule" "apim_clients" {
  for_each                    = local.regions
  name                        = "allow-https-clients"
  priority                    = 300
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "443"
  source_address_prefix       = "VirtualNetwork"
  destination_address_prefix  = "VirtualNetwork"
  resource_group_name         = azurerm_resource_group.region[each.key].name
  network_security_group_name = azurerm_network_security_group.apim[each.key].name
}

resource "azurerm_subnet_network_security_group_association" "apim" {
  for_each                  = local.regions
  subnet_id                 = azurerm_subnet.apim[each.key].id
  network_security_group_id = azurerm_network_security_group.apim[each.key].id
}

# --- Simulated on-premises ----------------------------------------------------
resource "azurerm_virtual_network" "onprem" {
  name                = "vnet-${var.prefix}-onprem"
  location            = azurerm_resource_group.onprem.location
  resource_group_name = azurerm_resource_group.onprem.name
  address_space       = [local.onprem_cidr]
  tags                = local.common_tags
}

resource "azurerm_subnet" "onprem_vm" {
  name                            = "snet-clients"
  resource_group_name             = azurerm_resource_group.onprem.name
  virtual_network_name            = azurerm_virtual_network.onprem.name
  address_prefixes                = [local.onprem_vm_subnet]
  default_outbound_access_enabled = true
}

resource "azurerm_virtual_network_peering" "onprem_to_region" {
  for_each                     = local.regions
  name                         = "onprem-to-${each.value.short}"
  resource_group_name          = azurerm_resource_group.onprem.name
  virtual_network_name         = azurerm_virtual_network.onprem.name
  remote_virtual_network_id    = azurerm_virtual_network.region[each.key].id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = true
  lifecycle {
    ignore_changes = [allow_virtual_network_access]
  }
}

resource "azurerm_virtual_network_peering" "region_to_onprem" {
  for_each                     = local.regions
  name                         = "${each.value.short}-to-onprem"
  resource_group_name          = azurerm_resource_group.region[each.key].name
  virtual_network_name         = azurerm_virtual_network.region[each.key].name
  remote_virtual_network_id    = azurerm_virtual_network.onprem.id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = true
  lifecycle {
    ignore_changes = [allow_virtual_network_access]
  }
}

# --- Application Gateway (internet ingress) ------------------------------------
resource "azurerm_subnet" "agw" {
  for_each                        = var.deploy_internet_ingress ? local.regions : {}
  name                            = "snet-agw"
  resource_group_name             = azurerm_resource_group.region[each.key].name
  virtual_network_name            = azurerm_virtual_network.region[each.key].name
  address_prefixes                = [each.value.agw_subnet]
  default_outbound_access_enabled = true
}

resource "azurerm_network_security_group" "agw" {
  for_each            = var.deploy_internet_ingress ? local.regions : {}
  name                = "nsg-${var.prefix}-agw-${each.value.short}"
  location            = each.value.location
  resource_group_name = azurerm_resource_group.region[each.key].name
  tags                = local.common_tags
}

# Only Front Door may reach the gateway listener. S05 adds a higher-priority deny
# for AzureFrontDoor.Backend here to take the whole primary internet path down.
resource "azurerm_network_security_rule" "agw_frontdoor" {
  for_each                    = var.deploy_internet_ingress ? local.regions : {}
  name                        = "allow-frontdoor-http"
  priority                    = 200
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "80"
  source_address_prefix       = "AzureFrontDoor.Backend"
  destination_address_prefix  = "*"
  resource_group_name         = azurerm_resource_group.region[each.key].name
  network_security_group_name = azurerm_network_security_group.agw[each.key].name
}

resource "azurerm_network_security_rule" "agw_gwmgr" {
  for_each                    = var.deploy_internet_ingress ? local.regions : {}
  name                        = "allow-gateway-manager"
  priority                    = 210
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "65200-65535"
  source_address_prefix       = "GatewayManager"
  destination_address_prefix  = "*"
  resource_group_name         = azurerm_resource_group.region[each.key].name
  network_security_group_name = azurerm_network_security_group.agw[each.key].name
}

resource "azurerm_network_security_rule" "agw_lb" {
  for_each                    = var.deploy_internet_ingress ? local.regions : {}
  name                        = "allow-azure-lb"
  priority                    = 220
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "*"
  source_port_range           = "*"
  destination_port_range      = "*"
  source_address_prefix       = "AzureLoadBalancer"
  destination_address_prefix  = "*"
  resource_group_name         = azurerm_resource_group.region[each.key].name
  network_security_group_name = azurerm_network_security_group.agw[each.key].name
}

resource "azurerm_subnet_network_security_group_association" "agw" {
  for_each                  = var.deploy_internet_ingress ? local.regions : {}
  subnet_id                 = azurerm_subnet.agw[each.key].id
  network_security_group_id = azurerm_network_security_group.agw[each.key].id
  depends_on = [
    azurerm_network_security_rule.agw_frontdoor,
    azurerm_network_security_rule.agw_gwmgr,
    azurerm_network_security_rule.agw_lb,
  ]
}

