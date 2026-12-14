# -----------------------------------------------------------------------------
# Chaos Studio: scenario S01 "APIM region outage".
#
# Fault: NSG Security Rule (version 1.1) on the PRIMARY APIM subnet NSG. For the
# experiment's duration it inserts a Deny (priority 100) for traffic from
#   - the on-premises range        -> internal consumers lose the gateway
#   - the primary App Gateway subnet -> Front Door sees the origin go unhealthy
# so both consumer paths fail exactly as in a regional APIM outage, while the
# Azure control plane stays usable. The rule is removed when the experiment ends
# or is cancelled. scripts fallback: scenarios/s01-apim-region-outage/inject.ps1 -UseScript
# -----------------------------------------------------------------------------

locals {
  chaos_enabled  = var.deploy_chaos
  chaos_api      = "2025-01-01"
  chaos_sources  = concat([local.onprem_cidr], var.deploy_internet_ingress ? [local.regions.primary.agw_subnet] : [])
  chaos_rule     = "chaos-deny-apim-clients"
  chaos_duration = "PT30M"
}

resource "azapi_resource" "chaos_target_nsg" {
  count                     = local.chaos_enabled ? 1 : 0
  type                      = "Microsoft.Chaos/targets@${local.chaos_api}"
  name                      = "Microsoft-NetworkSecurityGroup"
  parent_id                 = azurerm_network_security_group.apim["primary"].id
  schema_validation_enabled = false
  body = {
    properties = {}
  }
}

resource "azapi_resource" "chaos_capability_nsg" {
  count                     = local.chaos_enabled ? 1 : 0
  type                      = "Microsoft.Chaos/targets/capabilities@${local.chaos_api}"
  name                      = "SecurityRule-1.1"
  parent_id                 = azapi_resource.chaos_target_nsg[0].id
  schema_validation_enabled = false
  body = {
    properties = {}
  }
}

resource "azapi_resource" "chaos_experiment" {
  count                     = local.chaos_enabled ? 1 : 0
  type                      = "Microsoft.Chaos/experiments@${local.chaos_api}"
  name                      = "chaos-${var.prefix}-apim-eus2-outage"
  parent_id                 = azurerm_resource_group.region["primary"].id
  location                  = var.primary_location
  schema_validation_enabled = false
  tags                      = local.common_tags

  identity {
    type = "SystemAssigned"
  }

  body = {
    properties = {
      selectors = [{
        type = "List"
        id   = "apim-nsg"
        targets = [{
          type = "ChaosTarget"
          id   = azapi_resource.chaos_target_nsg[0].id
        }]
      }]
      steps = [{
        name = "Regional APIM outage"
        branches = [{
          name = "Deny clients to primary APIM"
          actions = [{
            type       = "continuous"
            name       = "urn:csci:microsoft:networkSecurityGroup:securityRule/1.1"
            duration   = local.chaos_duration
            selectorId = "apim-nsg"
            parameters = [
              { key = "name", value = local.chaos_rule },
              { key = "protocol", value = "Any" },
              { key = "sourceAddresses", value = jsonencode(local.chaos_sources) },
              { key = "destinationAddresses", value = jsonencode(["*"]) },
              { key = "action", value = "Deny" },
              { key = "destinationPortRanges", value = jsonencode(["*"]) },
              { key = "sourcePortRanges", value = jsonencode(["*"]) },
              { key = "priority", value = "100" },
              { key = "direction", value = "Inbound" },
              # Known issue (fault library): flushConnection=true can fail the
              # fault with FlushingNetworkSecurityGroupConnectionIsNotEnabled.
              { key = "flushConnection", value = "false" },
            ]
          }]
        }]
      }]
    }
  }

  response_export_values = ["identity.principalId"]
  depends_on             = [azapi_resource.chaos_capability_nsg]

  # The Chaos experiments PUT silently drops tags; they are applied by
  # azapi_update_resource.chaos_experiment_tags instead.
  lifecycle {
    ignore_changes = [tags]
  }
}

resource "azapi_update_resource" "chaos_experiment_tags" {
  count     = local.chaos_enabled ? 1 : 0
  type      = "Microsoft.Resources/tags@2021-04-01"
  name      = "default"
  parent_id = azapi_resource.chaos_experiment[0].id
  body = {
    properties = {
      tags = local.common_tags
    }
  }
}

resource "azurerm_role_assignment" "chaos_nsg" {
  count                = local.chaos_enabled ? 1 : 0
  scope                = azurerm_network_security_group.apim["primary"].id
  role_definition_name = "Network Contributor"
  principal_id         = azapi_resource.chaos_experiment[0].identity[0].principal_id
}
