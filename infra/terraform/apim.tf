# -----------------------------------------------------------------------------
# Azure API Management: one independent instance per region (NOT multi-region
# Premium). Each runs in INTERNAL VNet mode (stv2) and serves the same private
# hostname with the same certificate, the same API and the same JWT policy.
# Failover = repoint the private DNS record (internal clients) / Front Door
# origin priority (internet clients); no client changes.
#
# SKU changes (Developer -> Premium promotion of the DR instance during a
# failover) are out-of-band, so sku_name is in ignore_changes.
# -----------------------------------------------------------------------------

resource "azurerm_public_ip" "apim" {
  for_each            = local.regions
  name                = "pip-${var.prefix}-apim-${each.value.short}"
  location            = each.value.location
  resource_group_name = azurerm_resource_group.region[each.key].name
  allocation_method   = "Static"
  sku                 = "Standard"
  domain_name_label   = "apim-${var.prefix}-${each.value.short}-${local.s}"
  tags                = local.common_tags

  # Some tenants stamp FirstPartyUsage ip_tags via policy; ignoring avoids a forced replacement.
  lifecycle {
    ignore_changes = [ip_tags]
  }
}

resource "azurerm_api_management" "region" {
  for_each             = local.regions
  name                 = "apim-${var.prefix}-${each.value.short}-${local.s}"
  location             = each.value.location
  resource_group_name  = azurerm_resource_group.region[each.key].name
  publisher_name       = "Contoso Platform Team"
  publisher_email      = var.publisher_email
  sku_name             = each.value.apim_sku
  virtual_network_type = "Internal"
  public_ip_address_id = azurerm_public_ip.apim[each.key].id
  tags                 = merge(local.common_tags, { regionRole = each.value.role })

  virtual_network_configuration {
    subnet_id = azurerm_subnet.apim[each.key].id
  }

  identity {
    type = "SystemAssigned"
  }

  depends_on = [
    azurerm_subnet_network_security_group_association.apim,
    azurerm_network_security_rule.apim_mgmt,
    azurerm_network_security_rule.apim_lb,
  ]

  lifecycle {
    ignore_changes = [sku_name]
  }
}

resource "azurerm_role_assignment" "apim_kv" {
  for_each             = local.regions
  scope                = azurerm_key_vault.lab.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_api_management.region[each.key].identity[0].principal_id
}

resource "time_sleep" "apim_kv_rbac" {
  depends_on      = [azurerm_role_assignment.apim_kv]
  create_duration = "90s"
}

resource "azurerm_api_management_custom_domain" "region" {
  for_each          = local.regions
  api_management_id = azurerm_api_management.region[each.key].id

  gateway {
    host_name                    = var.api_hostname
    key_vault_certificate_id     = azurerm_key_vault_certificate.api.versionless_secret_id
    negotiate_client_certificate = false
    default_ssl_binding          = true
  }

  depends_on = [time_sleep.apim_kv_rbac]
}

# Every response says which regional gateway served it.
resource "azurerm_api_management_policy" "region" {
  for_each          = local.regions
  api_management_id = azurerm_api_management.region[each.key].id
  xml_content       = <<-XML
    <policies>
      <inbound />
      <backend>
        <forward-request />
      </backend>
      <outbound>
        <set-header name="x-apim-region" exists-action="override">
          <value>@(context.Deployment.Region)</value>
        </set-header>
      </outbound>
      <on-error>
        <set-header name="x-apim-region" exists-action="override">
          <value>@(context.Deployment.Region)</value>
        </set-header>
      </on-error>
    </policies>
  XML
}

# --- Orders API (Entra ID protected) --------------------------------------------
resource "azurerm_api_management_api" "orders" {
  for_each              = local.regions
  name                  = "orders-api"
  resource_group_name   = azurerm_resource_group.region[each.key].name
  api_management_name   = azurerm_api_management.region[each.key].name
  revision              = "1"
  display_name          = "Orders API"
  path                  = "orders-api"
  protocols             = ["https"]
  subscription_required = false
  service_url           = "https://${azurerm_container_app.orders[each.key].ingress[0].fqdn}"

  import {
    content_format = "openapi"
    content_value  = file("${path.module}/../../apps/orders-api/openapi.yaml")
  }
}

# Lab mitigation for the HTTP hop AFD -> AGW: requests that arrive from this
# region's App Gateway subnet must carry OUR Front Door profile ID
# (X-Azure-FDID), so another tenant's Front Door cannot use the AGW. Internal
# clients (on-prem) do not come from the AGW subnet and are not affected. The
# gateway-health API is exempt (the AGW's own probe has no X-Azure-FDID).
locals {
  afd_fdid = var.deploy_internet_ingress ? azurerm_cdn_frontdoor_profile.lab[0].resource_guid : ""
}

resource "azurerm_api_management_api_policy" "orders" {
  for_each            = local.regions
  api_name            = azurerm_api_management_api.orders[each.key].name
  api_management_name = azurerm_api_management.region[each.key].name
  resource_group_name = azurerm_resource_group.region[each.key].name
  xml_content         = <<-XML
    <policies>
      <inbound>
        <base />
        %{~if var.deploy_internet_ingress~}
        <choose>
          <when condition="@(context.Request.IpAddress.StartsWith("${join(".", slice(split(".", split("/", each.value.agw_subnet)[0]), 0, 3))}.") ? context.Request.Headers.GetValueOrDefault("X-Azure-FDID", "") != "${local.afd_fdid}" : false)">
            <return-response>
              <set-status code="403" reason="Forbidden" />
              <set-body>Requests through the App Gateway must come from this lab's Front Door profile.</set-body>
            </return-response>
          </when>
        </choose>
        %{~endif~}
        <validate-jwt header-name="Authorization" failed-validation-httpcode="401" failed-validation-error-message="A valid Entra ID access token with the Orders.Read app role is required." require-scheme="Bearer">
          <openid-config url="https://login.microsoftonline.com/${local.tenant_id}/v2.0/.well-known/openid-configuration" />
          <audiences>
            <audience>${azuread_application.api.client_id}</audience>
            <audience>api://${azuread_application.api.client_id}</audience>
          </audiences>
          <issuers>
            <issuer>https://login.microsoftonline.com/${local.tenant_id}/v2.0</issuer>
            <issuer>https://sts.windows.net/${local.tenant_id}/</issuer>
          </issuers>
          <required-claims>
            <claim name="roles" match="any">
              <value>Orders.Read</value>
            </claim>
          </required-claims>
        </validate-jwt>
      </inbound>
      <backend>
        <base />
      </backend>
      <outbound>
        <base />
      </outbound>
      <on-error>
        <base />
      </on-error>
    </policies>
  XML

  lifecycle {
    precondition {
      condition     = endswith(each.value.agw_subnet, "/24")
      error_message = "The X-Azure-FDID check matches the App Gateway subnet by its first three octets, so agw_subnet must be a /24."
    }
  }
}

# --- Anonymous gateway health API -----------------------------------------------
# GET /health/ answers from the gateway itself (liveness, which region serves).
# GET /health/deep also calls this region's orders-api /healthz and returns 503
# if the backend is not healthy: Front Door and App Gateway probe this path, so
# a broken backend takes the region's origin out of rotation.
resource "azurerm_api_management_api" "health" {
  for_each              = local.regions
  name                  = "gateway-health"
  resource_group_name   = azurerm_resource_group.region[each.key].name
  api_management_name   = azurerm_api_management.region[each.key].name
  revision              = "1"
  display_name          = "Gateway health"
  path                  = "health"
  protocols             = ["https"]
  subscription_required = false
}

resource "azurerm_api_management_api_operation" "health" {
  for_each            = local.regions
  operation_id        = "get-health"
  api_name            = azurerm_api_management_api.health[each.key].name
  api_management_name = azurerm_api_management.region[each.key].name
  resource_group_name = azurerm_resource_group.region[each.key].name
  display_name        = "Gateway health"
  method              = "GET"
  url_template        = "/"
}

resource "azurerm_api_management_api_operation" "health_deep" {
  for_each            = local.regions
  operation_id        = "get-health-deep"
  api_name            = azurerm_api_management_api.health[each.key].name
  api_management_name = azurerm_api_management.region[each.key].name
  resource_group_name = azurerm_resource_group.region[each.key].name
  display_name        = "Deep health (gateway + regional backend)"
  method              = "GET"
  url_template        = "/deep"
}

resource "azurerm_api_management_api_policy" "health" {
  for_each            = local.regions
  api_name            = azurerm_api_management_api.health[each.key].name
  api_management_name = azurerm_api_management.region[each.key].name
  resource_group_name = azurerm_resource_group.region[each.key].name
  xml_content         = <<-XML
    <policies>
      <inbound>
        <base />
        <choose>
          <when condition="@(context.Operation.Id == "get-health-deep")">
            <send-request mode="new" response-variable-name="backendHealth" timeout="5" ignore-error="true">
              <set-url>https://${azurerm_container_app.orders[each.key].ingress[0].fqdn}/healthz</set-url>
              <set-method>GET</set-method>
            </send-request>
            <set-variable name="backendStatus" value="@(context.Variables.GetValueOrDefault("backendHealth", (IResponse)null) == null ? 0 : context.Variables.GetValueOrDefault("backendHealth", (IResponse)null).StatusCode)" />
            <choose>
              <when condition="@((int)context.Variables["backendStatus"] == 200)">
                <return-response>
                  <set-status code="200" reason="OK" />
                  <set-header name="Content-Type" exists-action="override">
                    <value>application/json</value>
                  </set-header>
                  <set-body>@("{\"status\":\"ok\",\"gateway\":\"" + context.Deployment.ServiceName + "\",\"region\":\"" + context.Deployment.Region + "\",\"role\":\"${each.value.role}\",\"backend\":200}")</set-body>
                </return-response>
              </when>
              <otherwise>
                <return-response>
                  <set-status code="503" reason="Backend unhealthy" />
                  <set-header name="Content-Type" exists-action="override">
                    <value>application/json</value>
                  </set-header>
                  <set-body>@("{\"status\":\"unhealthy\",\"gateway\":\"" + context.Deployment.ServiceName + "\",\"region\":\"" + context.Deployment.Region + "\",\"role\":\"${each.value.role}\",\"backend\":" + ((int)context.Variables["backendStatus"]).ToString() + "}")</set-body>
                </return-response>
              </otherwise>
            </choose>
          </when>
          <otherwise>
            <return-response>
              <set-status code="200" reason="OK" />
              <set-header name="Content-Type" exists-action="override">
                <value>application/json</value>
              </set-header>
              <set-body>@("{\"status\":\"ok\",\"gateway\":\"" + context.Deployment.ServiceName + "\",\"region\":\"" + context.Deployment.Region + "\",\"role\":\"${each.value.role}\"}")</set-body>
            </return-response>
          </otherwise>
        </choose>
      </inbound>
      <backend>
        <base />
      </backend>
      <outbound>
        <base />
      </outbound>
      <on-error>
        <base />
      </on-error>
    </policies>
  XML
  depends_on = [
    azurerm_api_management_api_operation.health,
    azurerm_api_management_api_operation.health_deep,
  ]
}

# Gateway logs (ApiManagementGatewayLogs, resource-specific) for the SRE agents.
resource "azurerm_monitor_diagnostic_setting" "apim" {
  for_each                       = local.regions
  name                           = "to-law"
  target_resource_id             = azurerm_api_management.region[each.key].id
  log_analytics_workspace_id     = azurerm_log_analytics_workspace.lab.id
  log_analytics_destination_type = "Dedicated"

  enabled_log {
    category = "GatewayLogs"
  }

  enabled_metric {
    category = "AllMetrics"
  }
}
