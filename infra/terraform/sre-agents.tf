# -----------------------------------------------------------------------------
# Azure SRE Agents (Microsoft.App/agents): one per region, so DR orchestration
# survives the loss of the primary region.
#
#   sre-ops-eus2  East US 2   day-to-day app/workload agent. Owns the in-region
#                             app-lab-* alerts (5xx, latency, throttling on the
#                             regional APIM) through its own Azure Monitor
#                             incident platform - in production these come from
#                             ServiceNow - and consults the DR agent over A2A.
#   sre-dr-cus    Central US  DR orchestrator. Owns the Azure Monitor incident
#                             platform (dr-lab-* alerts), the P1 HTTP trigger and
#                             the daily DR readiness task. Its region, resource
#                             group, identity and the monitoring plane it reads
#                             are all outside the primary region.
#
# Both see all four resource groups. Both start READ-ONLY on Azure
# (Reader / Monitoring Reader / Log Analytics Reader); write roles for the
# failover runbook are opt-in: scripts/enable-sre-remediation.ps1.
# Data-plane objects (prompts, subagents, skills, knowledge, incident filters,
# scheduled task, HTTP trigger) are applied by scripts/configure-sre-agent.ps1.
# A2A connections and VNet integration are portal steps (docs/AZURE-SRE-AGENT-SETUP.md).
# -----------------------------------------------------------------------------

locals {
  sre_agents = var.deploy_sre_agents ? {
    ops = {
      name     = "sre-ops-eus2"
      location = var.primary_location
      rg_key   = "primary"
      incident = true # in-region app-lab-* alerts (stand-in for the production ServiceNow feed)
    }
    dr = {
      name     = "sre-dr-cus"
      location = var.dr_location
      rg_key   = "dr"
      incident = true
    }
  } : {}

  sre_managed_rgs = [
    azurerm_resource_group.global.id,
    azurerm_resource_group.region["primary"].id,
    azurerm_resource_group.region["dr"].id,
    azurerm_resource_group.onprem.id,
  ]

  sre_reader_roles = ["Reader", "Monitoring Reader", "Log Analytics Reader"]

  # agent x identity x rg x role
  sre_role_grants = merge([
    for ak, a in local.sre_agents : merge([
      for idk in ["uami", "system"] : merge([
        for rgi, rg in local.sre_managed_rgs : {
          for role in local.sre_reader_roles :
          "${ak}-${idk}-${rgi}-${replace(role, " ", "")}" => { agent = ak, identity = idk, scope = rg, role = role }
        }
      ]...)
    ]...)
  ]...)

  sre_agent_admin_role_id = "e79298df-d852-4c6d-84f9-5d13249d1e55"
  sre_a2a_caller_role_id  = "40c75cfd-e05f-496e-ab43-b82ca3eb3a16" # SRE Agent Agent-to-Agent Caller
}

resource "azurerm_user_assigned_identity" "sre" {
  for_each            = local.sre_agents
  name                = "id-${each.value.name}"
  location            = each.value.location
  resource_group_name = azurerm_resource_group.region[each.value.rg_key].name
  tags                = local.common_tags
}

resource "azapi_resource" "sre_agent" {
  for_each                  = local.sre_agents
  type                      = "Microsoft.App/agents@2026-01-01"
  name                      = each.value.name
  parent_id                 = azurerm_resource_group.region[each.value.rg_key].id
  location                  = each.value.location
  schema_validation_enabled = false
  tags                      = merge(local.common_tags, { agentRole = each.key })

  # Both identity types are required: UserAssigned carries actions/connectors,
  # SystemAssigned backs the agent's own infrastructure (otherwise the service
  # creates a previous-generation agent).
  identity {
    type         = "SystemAssigned, UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.sre[each.key].id]
  }

  body = {
    properties = merge({
      upgradeChannel = "Stable"
      actionConfiguration = {
        mode        = var.sre_agent_mode
        accessLevel = "High"
        identity    = azurerm_user_assigned_identity.sre[each.key].id
      }
      knowledgeGraphConfiguration = {
        identity         = azurerm_user_assigned_identity.sre[each.key].id
        managedResources = local.sre_managed_rgs
      }
      logConfiguration = {
        applicationInsightsConfiguration = {
          appId            = azurerm_application_insights.lab.app_id
          connectionString = azurerm_application_insights.lab.connection_string
        }
      }
      }, each.value.incident ? {
      incidentManagementConfiguration = {
        type           = "AzMonitor"
        connectionName = "azmonitor"
      }
    } : {})
  }

  response_export_values = ["properties.agentEndpoint", "identity.principalId"]
}

locals {
  sre_connectors = merge([
    for ak, a in local.sre_agents : {
      "${ak}-law" = {
        agent = ak
        name  = "lab-log-analytics"
        properties = {
          dataConnectorType = "LogAnalytics"
          dataSource        = azurerm_log_analytics_workspace.lab.id
          extendedProperties = {
            armResourceId = azurerm_log_analytics_workspace.lab.id
            resource      = { name = azurerm_log_analytics_workspace.lab.name }
          }
          identity = "system"
        }
      }
      "${ak}-appi" = {
        agent = ak
        name  = "lab-app-insights"
        properties = {
          dataConnectorType = "AppInsights"
          dataSource        = azurerm_application_insights.lab.id
          extendedProperties = {
            armResourceId = azurerm_application_insights.lab.id
            resource      = { name = azurerm_application_insights.lab.name }
            appId         = azurerm_application_insights.lab.app_id
          }
          identity = "system"
        }
      }
    }
  ]...)
}

resource "azapi_resource" "sre_connector" {
  for_each                  = local.sre_connectors
  type                      = "Microsoft.App/agents/connectors@2025-05-01-preview"
  name                      = each.value.name
  parent_id                 = azapi_resource.sre_agent[each.value.agent].id
  schema_validation_enabled = false
  body = {
    properties = each.value.properties
  }
}

resource "azurerm_role_assignment" "sre_reader" {
  for_each             = local.sre_role_grants
  scope                = each.value.scope
  role_definition_name = each.value.role
  principal_id         = each.value.identity == "uami" ? azurerm_user_assigned_identity.sre[each.value.agent].principal_id : azapi_resource.sre_agent[each.value.agent].identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

# Subscription Owner does not reach the agent's data plane: without this the
# agent deploys but its UI cannot be opened.
resource "azurerm_role_assignment" "sre_admin_deployer" {
  for_each           = local.sre_agents
  scope              = azapi_resource.sre_agent[each.key].id
  role_definition_id = "/subscriptions/${var.subscription_id}/providers/Microsoft.Authorization/roleDefinitions/${local.sre_agent_admin_role_id}"
  principal_id       = local.deployer
}

# Agent to Agent: each agent's user-assigned identity may call the other agent
# (ops -> dr: "regional event / DR readiness?"; dr -> ops: reachability check in S05).
# The incoming/outgoing connection objects themselves are portal-only (see docs/AZURE-SRE-AGENT-SETUP.md).
resource "azurerm_role_assignment" "sre_a2a_caller" {
  for_each = var.deploy_sre_agents ? { ops = "dr", dr = "ops" } : {}
  # each.key = caller, each.value = receiving agent
  scope              = azapi_resource.sre_agent[each.value].id
  role_definition_id = "/subscriptions/${var.subscription_id}/providers/Microsoft.Authorization/roleDefinitions/${local.sre_a2a_caller_role_id}"
  principal_id       = azurerm_user_assigned_identity.sre[each.key].principal_id
  principal_type     = "ServicePrincipal"
}

# Reader cannot call App Gateway backend health (it is a POST action), which the
# DR readiness check (#11) and the frontdoor-origin-health skill rely on.
resource "azurerm_role_definition" "sre_network_diagnostics" {
  count       = var.deploy_sre_agents ? 1 : 0
  name        = "${var.prefix}-sre-network-diagnostics-${local.s}"
  scope       = "/subscriptions/${var.subscription_id}"
  description = "Read-only diagnostic actions that Reader does not include (App Gateway backend health)."
  permissions {
    actions = [
      "Microsoft.Network/applicationGateways/backendhealth/action",
      "Microsoft.Network/applicationGateways/getBackendHealthOnDemand/action",
    ]
  }
  assignable_scopes = [azurerm_resource_group.region["primary"].id, azurerm_resource_group.region["dr"].id]
}

resource "azurerm_role_assignment" "sre_network_diagnostics" {
  for_each = var.deploy_sre_agents ? merge([
    for ak, a in local.sre_agents : {
      for rk in ["primary", "dr"] : "${ak}-${rk}" => { agent = ak, region = rk }
    }
  ]...) : {}
  scope              = azurerm_resource_group.region[each.value.region].id
  role_definition_id = azurerm_role_definition.sre_network_diagnostics[0].role_definition_resource_id
  principal_id       = azurerm_user_assigned_identity.sre[each.value.agent].principal_id
  principal_type     = "ServicePrincipal"
}

# Runbook smoke test (dr-runbook step 2, failback step 3): the agent runs /opt/lab/smoke.sh on the
# on-prem VM through az vm run-command before every DNS cutover. Reader cannot do that (runCommand is a
# POST action). The definition lives here; the assignment is opt-in with the other write roles, scoped
# to the VM only, by scripts/enable-sre-remediation.ps1. Polling the async result needs
# Microsoft.Compute/locations/operations/read, which the agents' subscription Reader already includes.
resource "azurerm_role_definition" "sre_smoke_test" {
  count       = var.deploy_sre_agents ? 1 : 0
  name        = "${var.prefix}-sre-smoke-test-${local.s}"
  scope       = "/subscriptions/${var.subscription_id}"
  description = "DR lab SRE agents: run the runbook smoke test on the on-prem client VM (az vm run-command invoke). No other VM write."
  permissions {
    actions = [
      "Microsoft.Compute/virtualMachines/read",
      "Microsoft.Compute/virtualMachines/runCommand/action",
    ]
  }
  assignable_scopes = [azurerm_resource_group.onprem.id]
}

# S10: the agents read Key Vault secret METADATA (versions, created/updated, expiry,
# tags) to investigate client-app auth failures - never secret values.
resource "azurerm_role_assignment" "sre_kv_reader" {
  for_each             = { for p in setproduct(keys(local.sre_agents), ["uami", "system"]) : "${p[0]}-${p[1]}" => { agent = p[0], identity = p[1] } }
  scope                = azurerm_key_vault.lab.id
  role_definition_name = "Key Vault Reader"
  principal_id         = each.value.identity == "uami" ? azurerm_user_assigned_identity.sre[each.value.agent].principal_id : azapi_resource.sre_agent[each.value.agent].identity[0].principal_id
  principal_type       = "ServicePrincipal"
}
