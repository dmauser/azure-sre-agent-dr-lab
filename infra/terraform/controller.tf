# -----------------------------------------------------------------------------
# Scenario Controller: a web console that shows the lab live (animated
# architecture, runbook progress, internet vs on-prem client views, timeline)
# and drives scenarios S01-S05. Hosted in the DR region (Central US) on its own
# resource group so it keeps working while East US 2 is "down".
#
#   rg-<prefix>-control-cus
#     ACR Basic                 image built by scripts/deploy-controller.ps1 (az acr build)
#     Container Apps env        consumption, logs to the lab Log Analytics workspace
#     Container App             1 replica, 0.5 vCPU / 1 GiB, built-in auth (Entra ID)
#     user-assigned identity    least-privilege reads + the scenario actions only
#
# Terraform owns everything except the running image tag: the app starts on a
# public placeholder image and deploy-controller.ps1 swaps in the real build
# (ignore_changes on the image keeps `terraform plan` clean afterwards).
# Guide: docs/CONTROLLER.md.
# -----------------------------------------------------------------------------

variable "deploy_controller" {
  description = "Deploy the Scenario Controller web console (Container App in the DR region, Entra sign-in)."
  type        = bool
  default     = true
}

variable "controller_allowed_user_object_ids" {
  description = "Optional Entra object ids allowed to sign in to the controller. Empty = any user in the tenant."
  type        = list(string)
  default     = []
}

locals {
  controller_enabled          = var.deploy_controller
  controller_app_name         = "ca-${var.prefix}-controller"
  controller_fqdn             = local.controller_enabled ? "${local.controller_app_name}.${azurerm_container_app_environment.controller[0].default_domain}" : ""
  controller_url              = local.controller_enabled ? "https://${local.controller_fqdn}" : ""
  controller_auth_secret_name = "microsoft-provider-authentication-secret"

  # Scopes where the controller's custom role is assignable / assigned.
  controller_action_scopes = local.controller_enabled ? merge(
    {
      dns_zone     = azurerm_private_dns_zone.api.id
      dr_app       = azurerm_container_app.orders["dr"].id
      dr_env       = azurerm_container_app_environment.region["dr"].id
      apim_nsg     = azurerm_network_security_group.apim["primary"].id
      vnet_primary = azurerm_virtual_network.region["primary"].id
      vnet_onprem  = azurerm_virtual_network.onprem.id
      # In-region scenarios S06-S09 (ops agent): env faults on the primary orders-api,
      # an APIM operation policy and the lab-load generator on the on-prem VM.
      primary_app  = azurerm_container_app.orders["primary"].id
      primary_env  = azurerm_container_app_environment.region["primary"].id
      apim_primary = azurerm_api_management.region["primary"].id
      onprem_vm    = azurerm_linux_virtual_machine.onprem.id
      # Resets close the scenario's alerts (alerts/changestate): log-search alerts live on the workspace;
      # container-app metric alerts and Front Door alerts are covered by primary_app / dr_app / afd_profile.
      law = azurerm_log_analytics_workspace.lab.id
    },
    var.deploy_internet_ingress ? {
      afd_profile = azurerm_cdn_frontdoor_profile.lab[0].id
      agw_nsg     = azurerm_network_security_group.agw["primary"].id
    } : {},
    local.chaos_enabled ? { chaos = azapi_resource.chaos_experiment[0].id } : {},
  ) : {}

  controller_reader_scopes = local.controller_enabled ? {
    global  = azurerm_resource_group.global.id
    primary = azurerm_resource_group.region["primary"].id
    dr      = azurerm_resource_group.region["dr"].id
    onprem  = azurerm_resource_group.onprem.id
    control = azurerm_resource_group.controller[0].id
  } : {}

  # Every setting backend/src/config.ts reads.
  controller_env = local.controller_enabled ? {
    PORT                        = "80"
    NODE_ENV                    = "production"
    AZURE_CLIENT_ID             = azurerm_user_assigned_identity.controller[0].client_id
    CONTROLLER_PRINCIPAL_ID     = azurerm_user_assigned_identity.controller[0].principal_id
    AZURE_SUBSCRIPTION_ID       = var.subscription_id
    AZURE_TENANT_ID             = local.tenant_id
    LAB_PREFIX                  = var.prefix
    RG_GLOBAL                   = azurerm_resource_group.global.name
    RG_PRIMARY                  = azurerm_resource_group.region["primary"].name
    RG_DR                       = azurerm_resource_group.region["dr"].name
    RG_ONPREM                   = azurerm_resource_group.onprem.name
    API_HOSTNAME                = var.api_hostname
    DNS_ZONE                    = azurerm_private_dns_zone.api.name
    DNS_RECORD                  = azurerm_private_dns_a_record.api.name
    APIM_PRIMARY_IP             = azurerm_api_management.region["primary"].private_ip_addresses[0]
    APIM_DR_IP                  = azurerm_api_management.region["dr"].private_ip_addresses[0]
    APIM_PRIMARY_NAME           = azurerm_api_management.region["primary"].name
    APIM_DR_NAME                = azurerm_api_management.region["dr"].name
    APIM_PRIMARY_NSG            = azurerm_network_security_group.apim["primary"].name
    AGW_PRIMARY_NSG             = var.deploy_internet_ingress ? azurerm_network_security_group.agw["primary"].name : ""
    ACA_APP_NAME                = "orders-api"
    EXPECTED_APP_IMAGE          = var.app_image
    AFD_PROFILE                 = var.deploy_internet_ingress ? azurerm_cdn_frontdoor_profile.lab[0].name : ""
    AFD_ORIGIN_GROUP            = var.deploy_internet_ingress ? azurerm_cdn_frontdoor_origin_group.apim[0].name : ""
    AFD_HOSTNAME                = var.deploy_internet_ingress ? azurerm_cdn_frontdoor_endpoint.api[0].host_name : ""
    CHAOS_EXPERIMENT_ID         = local.chaos_enabled ? azapi_resource.chaos_experiment[0].id : ""
    CHAOS_PRINCIPAL_ID          = local.chaos_enabled ? azapi_resource.chaos_experiment[0].identity[0].principal_id : ""
    LAW_CUSTOMER_ID             = azurerm_log_analytics_workspace.lab.workspace_id
    LAW_ID                      = azurerm_log_analytics_workspace.lab.id
    APPINSIGHTS_ID              = azurerm_application_insights.lab.id
    DCE_ENDPOINT                = azurerm_monitor_data_collection_endpoint.lab.logs_ingestion_endpoint
    DCR_IMMUTABLE_ID            = azurerm_monitor_data_collection_rule.lab.immutable_id
    ONPREM_VM_NAME              = azurerm_linux_virtual_machine.onprem.name
    ONPREM_VNET                 = azurerm_virtual_network.onprem.name
    PRIMARY_VNET                = azurerm_virtual_network.region["primary"].name
    PEERING_ONPREM_TO_PRIMARY   = azurerm_virtual_network_peering.onprem_to_region["primary"].name
    PEERING_PRIMARY_TO_ONPREM   = azurerm_virtual_network_peering.region_to_onprem["primary"].name
    API_AUDIENCE                = "api://${azuread_application.api.client_id}"
    KEY_VAULT_NAME              = azurerm_key_vault.lab.name
    CLIENT_SECRET_NAME          = azurerm_key_vault_secret.orders_client.name
    CLIENT_APP_ID               = azuread_application.client.client_id
    SRE_DR_AGENT_NAME           = var.deploy_sre_agents ? azapi_resource.sre_agent["dr"].name : ""
    SRE_OPS_AGENT_NAME          = var.deploy_sre_agents ? azapi_resource.sre_agent["ops"].name : ""
    SRE_DR_ENDPOINT             = var.deploy_sre_agents ? azapi_resource.sre_agent["dr"].output.properties.agentEndpoint : ""
    SRE_DR_PRINCIPAL_ID         = var.deploy_sre_agents ? azurerm_user_assigned_identity.sre["dr"].principal_id : ""
    SRE_DR_SYSTEM_PRINCIPAL_ID  = var.deploy_sre_agents ? azapi_resource.sre_agent["dr"].identity[0].principal_id : ""
    SRE_OPS_PRINCIPAL_ID        = var.deploy_sre_agents ? azurerm_user_assigned_identity.sre["ops"].principal_id : ""
    SRE_OPS_SYSTEM_PRINCIPAL_ID = var.deploy_sre_agents ? azapi_resource.sre_agent["ops"].identity[0].principal_id : ""
    WORKBOOK_URL                = "https://portal.azure.com/#@${local.tenant_id}/resource${azurerm_application_insights_workbook.dr_lab.id}/workbook"
  } : {}
}

resource "azurerm_resource_group" "controller" {
  count    = local.controller_enabled ? 1 : 0
  name     = "rg-${var.prefix}-control-${local.regions.dr.short}"
  location = var.dr_location
  tags     = local.common_tags
}

resource "azurerm_user_assigned_identity" "controller" {
  count               = local.controller_enabled ? 1 : 0
  name                = "id-${var.prefix}-controller-${local.s}"
  location            = azurerm_resource_group.controller[0].location
  resource_group_name = azurerm_resource_group.controller[0].name
  tags                = local.common_tags
}

resource "azurerm_container_registry" "controller" {
  count               = local.controller_enabled ? 1 : 0
  name                = "acr${var.prefix}ctl${local.s}"
  location            = azurerm_resource_group.controller[0].location
  resource_group_name = azurerm_resource_group.controller[0].name
  sku                 = "Basic"
  admin_enabled       = false
  tags                = local.common_tags
}

resource "azurerm_container_app_environment" "controller" {
  count                      = local.controller_enabled ? 1 : 0
  name                       = "cae-${var.prefix}-control-${local.s}"
  location                   = azurerm_resource_group.controller[0].location
  resource_group_name        = azurerm_resource_group.controller[0].name
  log_analytics_workspace_id = azurerm_log_analytics_workspace.lab.id
  tags                       = local.common_tags

  # Azure creates new environments with the Consumption workload profile; declare it so plan stays clean.
  workload_profile {
    name                  = "Consumption"
    workload_profile_type = "Consumption"
  }
}

# ----------------------------------------------------------------- RBAC (least privilege)

resource "azurerm_role_assignment" "controller_acr_pull" {
  count                = local.controller_enabled ? 1 : 0
  scope                = azurerm_container_registry.controller[0].id
  role_definition_name = "AcrPull"
  principal_id         = azurerm_user_assigned_identity.controller[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "controller_reader" {
  for_each             = local.controller_reader_scopes
  scope                = each.value
  role_definition_name = "Reader"
  principal_id         = azurerm_user_assigned_identity.controller[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "controller_law_reader" {
  count                = local.controller_enabled ? 1 : 0
  scope                = azurerm_log_analytics_workspace.lab.id
  role_definition_name = "Log Analytics Reader"
  principal_id         = azurerm_user_assigned_identity.controller[0].principal_id
  principal_type       = "ServicePrincipal"
}

# S02 writes simulated Service Health rows through the Logs Ingestion API.
resource "azurerm_role_assignment" "controller_dcr_publisher" {
  count                = local.controller_enabled ? 1 : 0
  scope                = azurerm_monitor_data_collection_rule.lab.id
  role_definition_name = "Monitoring Metrics Publisher"
  principal_id         = azurerm_user_assigned_identity.controller[0].principal_id
  principal_type       = "ServicePrincipal"
}

# Read SRE Agent threads (runbook tracker) and fire the S03 HTTP trigger.
resource "azurerm_role_assignment" "controller_sre_user" {
  count              = local.controller_enabled && var.deploy_sre_agents ? 1 : 0
  scope              = azapi_resource.sre_agent["dr"].id
  role_definition_id = "/subscriptions/${var.subscription_id}/providers/Microsoft.Authorization/roleDefinitions/2d84a65a-63b2-4343-bbb6-31105d857bc1" # SRE Agent Standard User
  principal_id       = azurerm_user_assigned_identity.controller[0].principal_id
  principal_type     = "ServicePrincipal"
}

# Exactly the writes the scenario cards and the manual failover / failback
# buttons perform; assigned only on the resources they touch (no RG-wide write).
resource "azurerm_role_definition" "controller_actions" {
  count       = local.controller_enabled ? 1 : 0
  name        = "${var.prefix}-scenario-controller-${local.s}"
  scope       = azurerm_resource_group.global.id
  description = "DR lab Scenario Controller: start/cancel the Chaos experiment, fault NSG rules, on-prem peering, DNS A record, Front Door origins, DR orders-api scale/image, primary orders-api env faults, primary APIM operation policies, on-prem VM run-command (load generator) and closing the lab alerts on reset."

  permissions {
    actions = [
      "Microsoft.Chaos/experiments/read",
      "Microsoft.Chaos/experiments/start/action",
      "Microsoft.Chaos/experiments/cancel/action",
      "Microsoft.Network/networkSecurityGroups/read",
      "Microsoft.Network/networkSecurityGroups/securityRules/read",
      "Microsoft.Network/networkSecurityGroups/securityRules/write",
      "Microsoft.Network/networkSecurityGroups/securityRules/delete",
      "Microsoft.Network/virtualNetworks/read",
      "Microsoft.Network/virtualNetworks/peer/action",
      "Microsoft.Network/virtualNetworks/virtualNetworkPeerings/read",
      "Microsoft.Network/virtualNetworks/virtualNetworkPeerings/write",
      "Microsoft.Network/privateDnsZones/read",
      "Microsoft.Network/privateDnsZones/A/read",
      "Microsoft.Network/privateDnsZones/A/write",
      "Microsoft.Cdn/profiles/read",
      "Microsoft.Cdn/profiles/originGroups/read",
      "Microsoft.Cdn/profiles/originGroups/origins/read",
      "Microsoft.Cdn/profiles/originGroups/origins/write",
      "Microsoft.App/containerApps/read",
      "Microsoft.App/containerApps/write",
      "Microsoft.App/managedEnvironments/read",
      "Microsoft.App/managedEnvironments/join/action",
      "Microsoft.ApiManagement/service/read",
      "Microsoft.ApiManagement/service/apis/read",
      "Microsoft.ApiManagement/service/apis/operations/read",
      "Microsoft.ApiManagement/service/apis/operations/policies/read",
      "Microsoft.ApiManagement/service/apis/operations/policies/write",
      "Microsoft.ApiManagement/service/apis/operations/policies/delete",
      "Microsoft.Compute/virtualMachines/read",
      "Microsoft.Compute/virtualMachines/runCommand/action",
      "Microsoft.AlertsManagement/alerts/read",
      "Microsoft.AlertsManagement/alerts/changestate/action",
    ]
  }

  assignable_scopes = [
    azurerm_resource_group.global.id,
    azurerm_resource_group.region["primary"].id,
    azurerm_resource_group.region["dr"].id,
    azurerm_resource_group.onprem.id,
  ]
}

resource "azurerm_role_assignment" "controller_actions" {
  for_each           = local.controller_action_scopes
  scope              = each.value
  role_definition_id = azurerm_role_definition.controller_actions[0].role_definition_resource_id
  principal_id       = azurerm_user_assigned_identity.controller[0].principal_id
  principal_type     = "ServicePrincipal"
}

# A VM run command (S06-S08 load generator) is asynchronous: its result is read from
# /subscriptions/<id>/providers/Microsoft.Compute/locations/<region>/operations/<id>, which
# ARM authorizes with Microsoft.Compute/locations/operations/read at subscription scope.
# This read-only, single-action role is the only subscription-scope grant the controller holds.
resource "azurerm_role_definition" "controller_compute_ops_read" {
  count       = local.controller_enabled ? 1 : 0
  name        = "${var.prefix}-scenario-controller-compute-ops-read-${local.s}"
  scope       = "/subscriptions/${var.subscription_id}"
  description = "DR lab Scenario Controller: read the status of asynchronous Compute operations (VM run-command results). Read-only."

  permissions {
    actions = ["Microsoft.Compute/locations/operations/read"]
  }

  assignable_scopes = ["/subscriptions/${var.subscription_id}"]
}

resource "azurerm_role_assignment" "controller_compute_ops_read" {
  count              = local.controller_enabled ? 1 : 0
  scope              = "/subscriptions/${var.subscription_id}"
  role_definition_id = azurerm_role_definition.controller_compute_ops_read[0].role_definition_resource_id
  principal_id       = azurerm_user_assigned_identity.controller[0].principal_id
  principal_type     = "ServicePrincipal"
}

# The controller calls the Orders API through Front Door like any internet
# client: same Orders.Read app role as the on-prem VM, no client secret.
resource "azuread_app_role_assignment" "controller" {
  count               = local.controller_enabled ? 1 : 0
  app_role_id         = random_uuid.orders_read_role.result
  principal_object_id = azurerm_user_assigned_identity.controller[0].principal_id
  resource_object_id  = azuread_service_principal.api.object_id
}

# ----------------------------------------------------------------- sign-in (Entra ID)

resource "azuread_application" "controller" {
  count            = local.controller_enabled ? 1 : 0
  display_name     = "${var.prefix}-scenario-controller-${local.s}"
  owners           = [data.azuread_client_config.current.object_id]
  sign_in_audience = "AzureADMyOrg"

  web {
    redirect_uris = ["${local.controller_url}/.auth/login/aad/callback"]
    implicit_grant {
      id_token_issuance_enabled = true
    }
  }

  required_resource_access {
    resource_app_id = "00000003-0000-0000-c000-000000000000" # Microsoft Graph
    resource_access {
      id   = "e1fe6dd8-ba31-4d61-89e7-88639da4683d" # User.Read (delegated)
      type = "Scope"
    }
  }
}

resource "azuread_service_principal" "controller" {
  count                        = local.controller_enabled ? 1 : 0
  client_id                    = azuread_application.controller[0].client_id
  owners                       = [data.azuread_client_config.current.object_id]
  app_role_assignment_required = length(var.controller_allowed_user_object_ids) > 0
}

resource "azuread_app_role_assignment" "controller_users" {
  for_each            = local.controller_enabled ? toset(var.controller_allowed_user_object_ids) : toset([])
  app_role_id         = "00000000-0000-0000-0000-000000000000" # default access
  principal_object_id = each.value
  resource_object_id  = azuread_service_principal.controller[0].object_id
}

resource "azuread_application_password" "controller" {
  count          = local.controller_enabled ? 1 : 0
  application_id = azuread_application.controller[0].id
  display_name   = "container-apps-easy-auth"
}

# ----------------------------------------------------------------- the app

resource "azurerm_container_app" "controller" {
  count                        = local.controller_enabled ? 1 : 0
  name                         = local.controller_app_name
  resource_group_name          = azurerm_resource_group.controller[0].name
  container_app_environment_id = azurerm_container_app_environment.controller[0].id
  revision_mode                = "Single"
  workload_profile_name        = "Consumption"
  tags                         = local.common_tags

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.controller[0].id]
  }

  registry {
    server   = azurerm_container_registry.controller[0].login_server
    identity = azurerm_user_assigned_identity.controller[0].id
  }

  secret {
    name  = local.controller_auth_secret_name
    value = azuread_application_password.controller[0].value
  }

  ingress {
    external_enabled = true
    target_port      = 80
    transport        = "auto"
    traffic_weight {
      latest_revision = true
      percentage      = 100
    }
  }

  template {
    min_replicas = 1
    max_replicas = 1

    container {
      name   = "controller"
      image  = "mcr.microsoft.com/k8se/quickstart:latest" # replaced by scripts/deploy-controller.ps1
      cpu    = 0.5
      memory = "1Gi"

      dynamic "env" {
        for_each = local.controller_env
        content {
          name  = env.key
          value = env.value
        }
      }

      liveness_probe {
        transport        = "HTTP"
        path             = "/healthz"
        port             = 80
        initial_delay    = 10
        interval_seconds = 30
      }
    }
  }

  lifecycle {
    # The image tag is owned by scripts/deploy-controller.ps1 (content-hash tag).
    ignore_changes = [template[0].container[0].image]
  }

  depends_on = [azurerm_role_assignment.controller_acr_pull]
}

# Container Apps built-in authentication: every request except /healthz must
# carry an Entra session; unauthenticated browsers are redirected to sign-in.
resource "azapi_resource" "controller_auth" {
  count     = local.controller_enabled ? 1 : 0
  type      = "Microsoft.App/containerApps/authConfigs@2024-03-01"
  name      = "current"
  parent_id = azurerm_container_app.controller[0].id

  body = {
    properties = {
      platform = { enabled = true }
      globalValidation = {
        unauthenticatedClientAction = "RedirectToLoginPage"
        redirectToProvider          = "azureactivedirectory"
        excludedPaths               = ["/healthz"]
      }
      identityProviders = {
        azureActiveDirectory = {
          enabled = true
          registration = {
            clientId                = azuread_application.controller[0].client_id
            clientSecretSettingName = local.controller_auth_secret_name
            openIdIssuer            = "https://login.microsoftonline.com/${local.tenant_id}/v2.0"
          }
        }
      }
      httpSettings = { requireHttps = true }
    }
  }
}

output "controller_url" { value = local.controller_url }
output "controller_app_name" { value = local.controller_enabled ? azurerm_container_app.controller[0].name : "" }
output "controller_rg" { value = local.controller_enabled ? azurerm_resource_group.controller[0].name : "" }
output "controller_acr_name" { value = local.controller_enabled ? azurerm_container_registry.controller[0].name : "" }
output "controller_principal_id" { value = local.controller_enabled ? azurerm_user_assigned_identity.controller[0].principal_id : "" }
output "controller_auth_client_id" { value = local.controller_enabled ? azuread_application.controller[0].client_id : "" }

# S10 (app registration failure): inject writes a bad/expiring version of the orders-client
# secret, reset re-writes the last good version. Data plane on that ONE secret only.
resource "azurerm_role_assignment" "controller_kv_client_secret" {
  count                = local.controller_enabled ? 1 : 0
  scope                = "${azurerm_key_vault.lab.id}/secrets/${azurerm_key_vault_secret.orders_client.name}"
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = azurerm_user_assigned_identity.controller[0].principal_id
  principal_type       = "ServicePrincipal"
}
