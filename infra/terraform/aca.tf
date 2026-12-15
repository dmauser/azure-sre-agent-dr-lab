# -----------------------------------------------------------------------------
# Backend: orders-api on an internal Azure Container Apps environment per
# region. The primary runs warm (min 1 replica); the DR copy is pilot light
# (min 0) and is scaled up during failover.
#
# min_replicas and env (APP_VERSION) are changed out-of-band by the failover
# runbook and by scenario S04 (config drift), so they are in ignore_changes:
# Terraform describes the initial state; the SRE Agent reconciles drift.
# -----------------------------------------------------------------------------

resource "azurerm_container_app_environment" "region" {
  for_each                           = local.regions
  name                               = "cae-${var.prefix}-${each.value.short}"
  location                           = each.value.location
  resource_group_name                = azurerm_resource_group.region[each.key].name
  log_analytics_workspace_id         = azurerm_log_analytics_workspace.lab.id
  infrastructure_subnet_id           = azurerm_subnet.aca[each.key].id
  infrastructure_resource_group_name = "rg-${var.prefix}-${each.key}-${each.value.short}-aca-infra"
  internal_load_balancer_enabled     = true
  zone_redundancy_enabled            = var.zone_redundant
  tags                               = local.common_tags

  workload_profile {
    name                  = "Consumption"
    workload_profile_type = "Consumption"
  }
}

resource "azurerm_container_app" "orders" {
  for_each                     = local.regions
  name                         = "orders-api"
  container_app_environment_id = azurerm_container_app_environment.region[each.key].id
  resource_group_name          = azurerm_resource_group.region[each.key].name
  revision_mode                = "Single"
  workload_profile_name        = "Consumption"
  tags                         = merge(local.common_tags, { regionRole = each.value.role })

  template {
    min_replicas = each.value.min_replicas
    max_replicas = 3

    container {
      name    = "orders-api"
      image   = var.app_image
      cpu     = 0.25
      memory  = "0.5Gi"
      command = ["node", "-e", local.orders_api_script]

      env {
        name  = "REGION"
        value = each.value.location
      }
      env {
        name  = "REGION_ROLE"
        value = each.value.role
      }
      env {
        name  = "APP_VERSION"
        value = var.app_version_primary
      }
      env {
        name  = "PORT"
        value = "8080"
      }

      readiness_probe {
        transport = "HTTP"
        port      = 8080
        path      = "/healthz"
      }
    }
  }

  ingress {
    # "external" inside an internal environment = reachable from the VNet (APIM).
    external_enabled = true
    target_port      = 8080
    transport        = "auto"
    traffic_weight {
      latest_revision = true
      percentage      = 100
    }
  }

  lifecycle {
    ignore_changes = [
      template[0].min_replicas,
      template[0].container[0].env,
    ]
  }
}

# Internal environments need private DNS for their default domain.
resource "azurerm_private_dns_zone" "aca" {
  for_each            = local.regions
  name                = azurerm_container_app_environment.region[each.key].default_domain
  resource_group_name = azurerm_resource_group.region[each.key].name
  tags                = local.common_tags
}

resource "azurerm_private_dns_a_record" "aca_wildcard" {
  for_each            = local.regions
  name                = "*"
  zone_name           = azurerm_private_dns_zone.aca[each.key].name
  resource_group_name = azurerm_resource_group.region[each.key].name
  ttl                 = 300
  records             = [azurerm_container_app_environment.region[each.key].static_ip_address]
}

resource "azurerm_private_dns_zone_virtual_network_link" "aca" {
  for_each              = local.regions
  name                  = "link-${each.value.short}"
  resource_group_name   = azurerm_resource_group.region[each.key].name
  private_dns_zone_name = azurerm_private_dns_zone.aca[each.key].name
  virtual_network_id    = azurerm_virtual_network.region[each.key].id
  tags                  = local.common_tags
}
