# -----------------------------------------------------------------------------
# Microsoft Entra ID: the API and its callers.
#
#   orders-api   (resource app)  exposes app role Orders.Read, issues v2 tokens,
#                                identifier URI api://<client-id>
#   orders-client (client app)   client-credentials caller, e.g. an on-prem
#                                batch job; secret stored in Key Vault and
#                                exercised every probe run (Target=client-app)
#   on-prem VM managed identity  also holds Orders.Read, so the internal and
#                                internet probes need no secret at all
#
# Both APIM instances validate the same tokens (same tenant, same audience),
# so a regional failover needs no identity change on any client.
# -----------------------------------------------------------------------------

resource "random_uuid" "orders_read_role" {}

resource "azuread_application" "api" {
  display_name     = "${var.prefix}-orders-api-${local.s}"
  owners           = [data.azuread_client_config.current.object_id]
  sign_in_audience = "AzureADMyOrg"

  api {
    requested_access_token_version = 2
  }

  app_role {
    allowed_member_types = ["Application"]
    description          = "Read orders through the Orders API."
    display_name         = "Orders.Read"
    enabled              = true
    id                   = random_uuid.orders_read_role.result
    value                = "Orders.Read"
  }

  lifecycle {
    # Managed by azuread_application_identifier_uri below.
    ignore_changes = [identifier_uris]
  }
}

resource "azuread_application_identifier_uri" "api" {
  application_id = azuread_application.api.id
  identifier_uri = "api://${azuread_application.api.client_id}"
}

resource "azuread_service_principal" "api" {
  client_id                    = azuread_application.api.client_id
  owners                       = [data.azuread_client_config.current.object_id]
  app_role_assignment_required = true
}

resource "azuread_application" "client" {
  display_name     = "${var.prefix}-orders-client-${local.s}"
  owners           = [data.azuread_client_config.current.object_id]
  sign_in_audience = "AzureADMyOrg"

  required_resource_access {
    resource_app_id = azuread_application.api.client_id
    resource_access {
      id   = random_uuid.orders_read_role.result
      type = "Role"
    }
  }
}

resource "azuread_service_principal" "client" {
  client_id = azuread_application.client.client_id
  owners    = [data.azuread_client_config.current.object_id]
}

resource "azuread_application_password" "client" {
  application_id = azuread_application.client.id
  display_name   = "lab-client-credentials"
}

# The client secret lives in Key Vault (never on disk): the on-prem "client-app"
# probe (files/client-probe.sh) reads the LATEST version on every run and mints
# a fresh client-credentials token, so an app-registration failure (secret
# revoked/expired in Entra, bad rotation in the vault, role removed) shows up
# within one probe interval. The vault expiry mirrors the Entra credential's
# end date, so expiry is visible to anyone with Key Vault Reader (the SRE
# agents) without Microsoft Graph permissions. Scenario S10 injects failures here.
resource "azurerm_role_assignment" "deployer_kv_secrets" {
  scope                = azurerm_key_vault.lab.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = local.deployer
}

resource "time_sleep" "kv_secrets_rbac" {
  depends_on      = [azurerm_role_assignment.deployer_kv_secrets]
  create_duration = "60s"
}

resource "azurerm_key_vault_secret" "orders_client" {
  name         = "orders-client-secret"
  value        = azuread_application_password.client.value
  key_vault_id = azurerm_key_vault.lab.id
  content_type = "entra-client-secret;appId=${azuread_application.client.client_id}"
  # Key Vault stores whole seconds; Entra returns fractions. Truncate so refresh shows no drift.
  expiration_date = formatdate("YYYY-MM-DD'T'hh:mm:ss'Z'", azuread_application_password.client.end_date)
  depends_on      = [time_sleep.kv_secrets_rbac]

  lifecycle {
    # `az keyvault secret set` (S10 inject/reset) adds a file-encoding tag; tags are lab bookkeeping, not config.
    ignore_changes = [tags]
  }
}

# The probe VM reads the secret (data plane, this secret only).
resource "azurerm_role_assignment" "onprem_kv_secret" {
  scope                = "${azurerm_key_vault.lab.id}/secrets/${azurerm_key_vault_secret.orders_client.name}"
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.onprem.principal_id
}

resource "azuread_app_role_assignment" "client" {
  app_role_id         = random_uuid.orders_read_role.result
  principal_object_id = azuread_service_principal.client.object_id
  resource_object_id  = azuread_service_principal.api.object_id
}

resource "azuread_app_role_assignment" "onprem_vm" {
  app_role_id         = random_uuid.orders_read_role.result
  principal_object_id = azurerm_user_assigned_identity.onprem.principal_id
  resource_object_id  = azuread_service_principal.api.object_id
}

# -----------------------------------------------------------------------------
# TLS for the private API hostname. One self-signed certificate, generated in
# Key Vault (PKCS#12, as APIM requires) and bound to BOTH gateways, so clients
# trust one certificate whichever region serves them. Clients trust it through
# the PEM written to the on-prem VM (in production use your enterprise CA).
# -----------------------------------------------------------------------------

resource "azurerm_key_vault" "lab" {
  name                       = "kv-${var.prefix}-${local.s}"
  location                   = azurerm_resource_group.global.location
  resource_group_name        = azurerm_resource_group.global.name
  tenant_id                  = local.tenant_id
  sku_name                   = "standard"
  rbac_authorization_enabled = true
  purge_protection_enabled   = false
  soft_delete_retention_days = 7
  tags                       = local.common_tags
}

resource "azurerm_role_assignment" "deployer_kv_certs" {
  scope                = azurerm_key_vault.lab.id
  role_definition_name = "Key Vault Certificates Officer"
  principal_id         = local.deployer
}

resource "time_sleep" "kv_rbac" {
  depends_on      = [azurerm_role_assignment.deployer_kv_certs]
  create_duration = "60s"
}

resource "azurerm_key_vault_certificate" "api" {
  name         = "api-gateway-tls"
  key_vault_id = azurerm_key_vault.lab.id
  depends_on   = [time_sleep.kv_rbac]

  certificate_policy {
    issuer_parameters {
      name = "Self"
    }
    key_properties {
      exportable = true
      key_size   = 2048
      key_type   = "RSA"
      reuse_key  = false
    }
    secret_properties {
      content_type = "application/x-pkcs12"
    }
    lifetime_action {
      action {
        action_type = "AutoRenew"
      }
      trigger {
        days_before_expiry = 30
      }
    }
    x509_certificate_properties {
      subject            = "CN=${var.api_hostname}"
      validity_in_months = 12
      key_usage          = ["digitalSignature", "keyEncipherment"]
      extended_key_usage = ["1.3.6.1.5.5.7.3.1"]
      subject_alternative_names {
        dns_names = [var.api_hostname]
      }
    }
  }
}

locals {
  api_cert_pem = join("\n", concat(
    ["-----BEGIN CERTIFICATE-----"],
    regexall(".{1,64}", azurerm_key_vault_certificate.api.certificate_data_base64),
    ["-----END CERTIFICATE-----", ""]
  ))
}
