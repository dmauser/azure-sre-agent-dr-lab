data "azurerm_client_config" "current" {}
data "azuread_client_config" "current" {}

resource "random_string" "suffix" {
  length  = 5
  upper   = false
  special = false
  numeric = true
}

locals {
  s         = random_string.suffix.result
  tenant_id = data.azurerm_client_config.current.tenant_id
  deployer  = data.azurerm_client_config.current.object_id
  zone_name = join(".", slice(split(".", var.api_hostname), 1, length(split(".", var.api_hostname))))
  api_label = split(".", var.api_hostname)[0]

  regions = {
    primary = {
      location     = var.primary_location
      short        = "eus2"
      role         = "primary"
      cidr         = "10.10.0.0/16"
      apim_subnet  = "10.10.1.0/24"
      aca_subnet   = "10.10.2.0/23"
      dns_subnet   = "10.10.4.0/28"
      agw_subnet   = "10.10.6.0/24"
      apim_sku     = var.apim_sku_primary
      min_replicas = 1
    }
    dr = {
      location     = var.dr_location
      short        = "cus"
      role         = "dr"
      cidr         = "10.20.0.0/16"
      apim_subnet  = "10.20.1.0/24"
      aca_subnet   = "10.20.2.0/23"
      dns_subnet   = "10.20.4.0/28"
      agw_subnet   = "10.20.6.0/24"
      apim_sku     = var.apim_sku_dr
      min_replicas = 0
    }
  }

  onprem_cidr       = "10.0.0.0/16"
  onprem_vm_subnet  = "10.0.1.0/24"
  sre_agent_subnet  = "10.20.5.0/27"
  alert_prefix      = "dr-lab-"
  common_tags       = merge(var.tags, { lab = "${var.prefix}-${local.s}", CostControl = "Ignore", SecurityControl = "Ignore" })
  orders_api_script = file("${path.module}/../../apps/orders-api/server.js")
}

resource "azurerm_resource_group" "global" {
  name     = "rg-${var.prefix}-global"
  location = var.dr_location
  tags     = local.common_tags
}

resource "azurerm_resource_group" "region" {
  for_each = local.regions
  name     = "rg-${var.prefix}-${each.key}-${each.value.short}"
  location = each.value.location
  tags     = local.common_tags
}

resource "azurerm_resource_group" "onprem" {
  name     = "rg-${var.prefix}-onprem"
  location = var.onprem_location
  tags     = local.common_tags
}
