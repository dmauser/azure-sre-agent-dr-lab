# -----------------------------------------------------------------------------
# Global monitoring plane (lives in the DR region so it survives losing the
# primary): Log Analytics, Application Insights, the custom tables the probe
# and the service-health simulator write to, and the alert rules that become
# SRE Agent incidents.
# -----------------------------------------------------------------------------

resource "azurerm_log_analytics_workspace" "lab" {
  name                = "law-${var.prefix}-${local.s}"
  location            = azurerm_resource_group.global.location
  resource_group_name = azurerm_resource_group.global.name
  sku                 = "PerGB2018"
  retention_in_days   = 30
  tags                = local.common_tags
}

resource "azurerm_application_insights" "lab" {
  name                = "appi-${var.prefix}-${local.s}"
  location            = azurerm_resource_group.global.location
  resource_group_name = azurerm_resource_group.global.name
  workspace_id        = azurerm_log_analytics_workspace.lab.id
  application_type    = "web"
  tags                = local.common_tags
}

# --- Custom tables --------------------------------------------------------------
locals {
  custom_tables = {
    ApiProbe_CL = [
      { name = "TimeGenerated", type = "datetime" },
      { name = "Target", type = "string" },
      { name = "Url", type = "string" },
      { name = "Status", type = "int" },
      { name = "LatencyMs", type = "int" },
      { name = "ApimRegion", type = "string" },
      { name = "BackendRegion", type = "string" },
      { name = "AppVersion", type = "string" },
      { name = "ResolvedIp", type = "string" },
      { name = "Source", type = "string" },
      { name = "Error", type = "string" },
      # Client-app probe only (S10): failing stage (keyvault|token|api|ok) and days until the vault secret expires.
      { name = "AuthStage", type = "string" },
      { name = "SecretExpiresInDays", type = "int" },
    ]
    SimulatedServiceHealth_CL = [
      { name = "TimeGenerated", type = "datetime" },
      { name = "TrackingId", type = "string" },
      { name = "Region", type = "string" },
      { name = "Services", type = "string" },
      { name = "Status", type = "string" },
      { name = "Severity", type = "string" },
      { name = "Title", type = "string" },
      { name = "Description", type = "string" },
    ]
  }
}

resource "azapi_resource" "table" {
  for_each  = local.custom_tables
  type      = "Microsoft.OperationalInsights/workspaces/tables@2022-10-01"
  name      = each.key
  parent_id = azurerm_log_analytics_workspace.lab.id
  body = {
    properties = {
      plan            = "Analytics"
      retentionInDays = 30
      schema = {
        name    = each.key
        columns = each.value
      }
    }
  }
}

resource "azurerm_monitor_data_collection_endpoint" "lab" {
  name                = "dce-${var.prefix}-${local.s}"
  location            = azurerm_resource_group.global.location
  resource_group_name = azurerm_resource_group.global.name
  tags                = local.common_tags
}

resource "azurerm_monitor_data_collection_rule" "lab" {
  name                        = "dcr-${var.prefix}-${local.s}"
  location                    = azurerm_resource_group.global.location
  resource_group_name         = azurerm_resource_group.global.name
  data_collection_endpoint_id = azurerm_monitor_data_collection_endpoint.lab.id
  tags                        = local.common_tags

  destinations {
    log_analytics {
      name                  = "law"
      workspace_resource_id = azurerm_log_analytics_workspace.lab.id
    }
  }

  dynamic "stream_declaration" {
    for_each = local.custom_tables
    content {
      stream_name = "Custom-${stream_declaration.key}"
      dynamic "column" {
        for_each = stream_declaration.value
        content {
          name = column.value.name
          type = column.value.type
        }
      }
    }
  }

  dynamic "data_flow" {
    for_each = local.custom_tables
    content {
      streams       = ["Custom-${data_flow.key}"]
      destinations  = ["law"]
      transform_kql = "source"
      output_stream = "Custom-${data_flow.key}"
    }
  }

  depends_on = [azapi_resource.table]
}

# Deployer posts simulated Service Health rows (scenario S02/S05).
resource "azurerm_role_assignment" "deployer_dcr" {
  scope                = azurerm_monitor_data_collection_rule.lab.id
  role_definition_name = "Monitoring Metrics Publisher"
  principal_id         = local.deployer
}

# --- Alerts ---------------------------------------------------------------------
locals {
  probe_alerts = {
    internal = { severity = 1, description = "On-premises clients cannot reach the Orders API through the private hostname (api.contoso.internal). Internal traffic only fails over when the private DNS record is repointed to the DR gateway." }
    internet = { severity = 2, description = "Internet clients are failing through Azure Front Door. Front Door fails over between regional origins automatically; investigate if this persists for more than a few minutes." }
  }
}

resource "azurerm_monitor_scheduled_query_rules_alert_v2" "api_unreachable" {
  for_each                = local.probe_alerts
  name                    = "${local.alert_prefix}api-unreachable-${each.key}"
  display_name            = "${local.alert_prefix}api-unreachable-${each.key}"
  description             = each.value.description
  location                = azurerm_resource_group.global.location
  resource_group_name     = azurerm_resource_group.global.name
  scopes                  = [azurerm_log_analytics_workspace.lab.id]
  severity                = each.value.severity
  evaluation_frequency    = "PT1M"
  window_duration         = "PT5M"
  auto_mitigation_enabled = true
  tags                    = local.common_tags

  # A failure = no answer from the application: connection failure/timeout (Status 0) or a 5xx
  # generated by the path (APIM, App Gateway, Front Door) without the backend's x-app-version
  # header. HTTP answers from the app itself (S06 5xx), 4xx (401/403 identity, 404) and 429
  # (S08 throttling) come from a reachable region and belong to the app-lab-* alerts.
  criteria {
    query                   = <<-KQL
      ApiProbe_CL
      | where Target == "${each.key}"
      | summarize Total = count(), Failures = countif(Status == 0 or (Status >= 500 and isempty(AppVersion))) by bin(TimeGenerated, 5m)
      | where Total > 0 and todouble(Failures) / Total >= 0.5
    KQL
    time_aggregation_method = "Count"
    operator                = "GreaterThan"
    threshold               = 0
    failing_periods {
      minimum_failing_periods_to_trigger_alert = 1
      number_of_evaluation_periods             = 1
    }
  }

  depends_on = [azapi_resource.table]
}

resource "azurerm_monitor_scheduled_query_rules_alert_v2" "service_health" {
  name                    = "${local.alert_prefix}service-health-${var.primary_location}"
  display_name            = "${local.alert_prefix}service-health-${var.primary_location}"
  description             = "Service Health reports an active incident affecting API Management, Container Apps or networking in the primary region (${var.primary_location}). Lab signal: SimulatedServiceHealth_CL; production uses the real Service Health alert."
  location                = azurerm_resource_group.global.location
  resource_group_name     = azurerm_resource_group.global.name
  scopes                  = [azurerm_log_analytics_workspace.lab.id]
  severity                = 1
  evaluation_frequency    = "PT1M"
  window_duration         = "PT15M"
  auto_mitigation_enabled = true
  tags                    = local.common_tags

  criteria {
    query                   = <<-KQL
      SimulatedServiceHealth_CL
      | summarize arg_max(TimeGenerated, *) by TrackingId
      | where Region == "${var.primary_location}" and Status == "Active"
    KQL
    time_aggregation_method = "Count"
    operator                = "GreaterThan"
    threshold               = 0
    failing_periods {
      minimum_failing_periods_to_trigger_alert = 1
      number_of_evaluation_periods             = 1
    }
  }

  depends_on = [azapi_resource.table]
}

# Heartbeat: the on-prem probe writes ApiProbe_CL every few seconds. No rows for
# 10 minutes means the probe (VM, token or ingestion) is down and the
# api-unreachable-* alerts are blind (they never fire on zero rows).
resource "azurerm_monitor_scheduled_query_rules_alert_v2" "probe_telemetry_missing" {
  name                    = "${local.alert_prefix}probe-telemetry-missing"
  display_name            = "${local.alert_prefix}probe-telemetry-missing"
  description             = "No ApiProbe_CL rows in the last 10 minutes: the on-premises probe VM, its managed identity token or DCE ingestion has stopped, so API reachability is not being measured."
  location                = azurerm_resource_group.global.location
  resource_group_name     = azurerm_resource_group.global.name
  scopes                  = [azurerm_log_analytics_workspace.lab.id]
  severity                = 2
  evaluation_frequency    = "PT5M"
  window_duration         = "PT10M"
  auto_mitigation_enabled = true
  tags                    = local.common_tags

  criteria {
    query                   = <<-KQL
      ApiProbe_CL
      | summarize Rows = count()
      | where Rows == 0
    KQL
    time_aggregation_method = "Count"
    operator                = "GreaterThan"
    threshold               = 0
    failing_periods {
      minimum_failing_periods_to_trigger_alert = 1
      number_of_evaluation_periods             = 1
    }
  }

  depends_on = [azapi_resource.table]
}

# --- In-region alerts (region-local ownership) -------------------------------------
# app-lab-* (NOT dr-lab-*): application problems inside one region that are fixed
# in place - roll back a release, restart, remove a bad policy - never by failing
# over. Signal: the regional APIM's own gateway logs (real consumer traffic), so
# the alert names the region that is degraded. Ownership is region-local
# (sre-agent/incident-filters.json): the ops agent's plans pick up the -eus2 alerts
# (app-incident-investigator), the DR agent's plans the -cus alerts
# (app-incident-investigator-cus). The owner tag follows the region.
locals {
  app_alert_prefix = "app-lab-"
  inregion_alerts = {
    "orders-5xx" = {
      severity    = 2
      description = "More than 5% of Orders API calls through this region's API Management return HTTP 5xx produced by the orders-api backend itself (gateway-generated 5xx such as backend unreachable are not counted - those are regional). Typical cause: a bad release of orders-api. Fix in place (roll back the revision); this is not a failover trigger."
      condition   = "| summarize Total = count(), Errors = countif(ResponseCode >= 500 and BackendResponseCode >= 500)\n| where Total >= 20 and Errors >= 10 and todouble(Errors) / Total >= 0.05"
    }
    "orders-latency" = {
      severity    = 3
      description = "p95 latency of Orders API calls through this region's API Management is above 1 second. Typical causes: a slow release, a slow dependency or saturation. Fix in place (roll back, restart, scale); this is not a failover trigger."
      condition   = "| where BackendResponseCode > 0\n| summarize Total = count(), P95 = percentile(TotalTime, 95)\n| where Total >= 20 and P95 > 1000"
    }
    "orders-throttled" = {
      severity    = 3
      description = "This region's API Management is rejecting Orders API calls with HTTP 429 (rate limit). Typical cause: a policy change with a too-low limit. Fix in place (correct or remove the policy); this is not a failover trigger."
      condition   = "| summarize Throttled = countif(ResponseCode == 429)\n| where Throttled >= 10"
    }
  }
  inregion_alert_rules = merge([
    for rk, r in local.regions : {
      for ak, a in local.inregion_alerts : "${ak}-${rk}" => merge(a, { region = rk, name = "${local.app_alert_prefix}${ak}-${r.short}" })
    }
  ]...)
}

resource "azurerm_monitor_scheduled_query_rules_alert_v2" "inregion" {
  for_each                = local.inregion_alert_rules
  name                    = each.value.name
  display_name            = each.value.name
  description             = "[${local.regions[each.value.region].location}] ${each.value.description}"
  location                = azurerm_resource_group.global.location
  resource_group_name     = azurerm_resource_group.global.name
  scopes                  = [azurerm_log_analytics_workspace.lab.id]
  severity                = each.value.severity
  evaluation_frequency    = "PT5M"
  window_duration         = "PT10M"
  auto_mitigation_enabled = true
  tags                    = merge(local.common_tags, { owner = local.regions[each.value.region].role == "dr" ? "sre-dr" : "sre-ops", regionRole = local.regions[each.value.region].role })

  criteria {
    query                   = <<-KQL
      ApiManagementGatewayLogs
      | where _ResourceId =~ "${azurerm_api_management.region[each.value.region].id}"
      | where ApiId == "orders-api"
      ${each.value.condition}
    KQL
    time_aggregation_method = "Count"
    operator                = "GreaterThan"
    threshold               = 0
    failing_periods {
      minimum_failing_periods_to_trigger_alert = 1
      number_of_evaluation_periods             = 1
    }
  }

  depends_on = [azurerm_monitor_diagnostic_setting.apim]
}

# In-region resilience (S09), same region-local ownership (ops agent for -eus2, DR agent
# for -cus): platform metrics of the orders-api Container App itself. Silent at baseline
# (RestartCount 0, Replicas = min).
# - orders-restarts-<region>: a replica restarted 3+ times (crash loop, OOM) - both regions.
# - orders-replicas-<region>: fewer running replicas than the configured floor - only
#   regions with min_replicas >= 1. There is deliberately no orders-replicas-cus: the DR
#   copy is pilot light at minReplicas 0, so 0 running replicas is its normal baseline and
#   a "below the floor" alert would either never fire (floor 0) or fire all the time.
locals {
  inregion_aca_alerts = merge(
    {
      for rk, r in local.regions : "restarts-${rk}" => {
        region      = rk
        name        = "${local.app_alert_prefix}orders-restarts-${r.short}"
        metric      = "RestartCount"
        operator    = "GreaterThan"
        threshold   = 2
        description = "An orders-api replica in this region restarted 3 or more times (crash loop, out-of-memory or a failing start-up). Fewer healthy replicas means less headroom and, with a single replica, short outages. Fix in place (roll back the revision, raise memory, scale out); this is not a failover trigger."
      }
    },
    {
      for rk, r in local.regions : "replicas-${rk}" => {
        region      = rk
        name        = "${local.app_alert_prefix}orders-replicas-${r.short}"
        metric      = "Replicas"
        operator    = "LessThan"
        threshold   = r.min_replicas
        description = "orders-api in this region has run fewer than ${r.min_replicas} replica(s) for 15 minutes (configured floor). The region serves traffic with no warm capacity, or not at all. Fix in place (check the revision, restore minReplicas, restart); fail over only if the region itself is down."
      } if r.min_replicas > 0
    }
  )
}

resource "azurerm_monitor_metric_alert" "inregion_aca" {
  for_each            = local.inregion_aca_alerts
  name                = each.value.name
  resource_group_name = azurerm_resource_group.global.name
  scopes              = [azurerm_container_app.orders[each.value.region].id]
  description         = "[${local.regions[each.value.region].location}] ${each.value.description}"
  severity            = 3
  frequency           = "PT5M"
  window_size         = "PT15M"
  auto_mitigate       = true
  tags                = merge(local.common_tags, { owner = local.regions[each.value.region].role == "dr" ? "sre-dr" : "sre-ops", regionRole = local.regions[each.value.region].role })

  criteria {
    metric_namespace = "Microsoft.App/containerApps"
    metric_name      = each.value.metric
    aggregation      = "Maximum"
    operator         = each.value.operator
    threshold        = each.value.threshold
  }
}

# Application identity (S10), also owned by the ops agent. Signal: the client-app probe
# (files/client-probe.sh) that runs the orders-client app registration end to end on every
# interval. Identity is tenant-global - both regional gateways validate the same tokens - so
# these are never failover triggers (the dr-lab-api-unreachable-* alerts only look at the
# internal/internet targets, which use the VM's managed identity, and stay green).
locals {
  identity_alerts = {
    "client-auth-failures" = {
      severity    = 2
      frequency   = "PT1M"
      window      = "PT5M"
      description = "The orders-client app registration is being rejected: at least 3 client-app probe runs in 5 minutes (and at least half of them) failed on a CREDENTIAL error. AuthStage shows where: keyvault (secret unreadable - 4xx from Key Vault), token (Entra rejected the client - e.g. AADSTS7000215 invalid secret, AADSTS7000222 expired secret) or api (401/403 from API Management validate-jwt, e.g. Orders.Read role removed). Connectivity failures (Status 0 timeouts, 5xx, 429) are NOT counted - those are regional and belong to the dr-lab-api-unreachable-* alerts. Identity is global: the DR region would fail identically, so never fail over - fix the credential (roll back the bad Key Vault version or rotate the secret) or the role assignment."
      # Credential failures only: keyvault/token 4xx (except 429) and api 401/403. A regional outage
      # makes the api stage time out (Status 0) and must not raise a false identity incident.
      query = <<-KQL
        ApiProbe_CL
        | where Target == "client-app"
        | extend CredFailure = case(AuthStage == "api", Status in (401, 403), AuthStage in ("keyvault", "token"), Status between (400 .. 499) and Status != 429, false)
        | summarize Total = count(), Failures = countif(CredFailure), Stage = take_anyif(AuthStage, CredFailure), Error = take_anyif(Error, CredFailure)
        | where Failures >= 3 and todouble(Failures) / Total >= 0.5
      KQL
    }
    "client-secret-expiring" = {
      severity    = 3
      frequency   = "PT5M"
      window      = "PT15M"
      description = "The orders-client secret in Key Vault (orders-client-secret) expires in 14 days or less. Rotate it before it expires: add a new credential to the app registration, write it as a new Key Vault version, then remove the old credential. Not a failover trigger."
      query       = <<-KQL
        ApiProbe_CL
        | where Target == "client-app" and SecretExpiresInDays >= 0
        | summarize DaysLeft = min(SecretExpiresInDays)
        | where DaysLeft <= 14
      KQL
    }
  }
}

resource "azurerm_monitor_scheduled_query_rules_alert_v2" "identity" {
  for_each                = local.identity_alerts
  name                    = "${local.app_alert_prefix}${each.key}"
  display_name            = "${local.app_alert_prefix}${each.key}"
  description             = "[global] ${each.value.description}"
  location                = azurerm_resource_group.global.location
  resource_group_name     = azurerm_resource_group.global.name
  scopes                  = [azurerm_log_analytics_workspace.lab.id]
  severity                = each.value.severity
  evaluation_frequency    = each.value.frequency
  window_duration         = each.value.window
  auto_mitigation_enabled = true
  tags                    = merge(local.common_tags, { owner = "sre-ops", regionRole = "global" })

  criteria {
    query                   = each.value.query
    time_aggregation_method = "Count"
    operator                = "GreaterThan"
    threshold               = 0
    failing_periods {
      minimum_failing_periods_to_trigger_alert = 1
      number_of_evaluation_periods             = 1
    }
  }

  depends_on = [azapi_resource.table]
}

# The real thing: Azure Service Health incidents for the lab's regions.
# No `services` filter: Service Health matches exact service display names and
# a wrong name silently never matches; the SRE agent filters by service instead.
resource "azurerm_monitor_activity_log_alert" "service_health" {
  name                = "${local.alert_prefix}real-service-health"
  location            = "global"
  resource_group_name = azurerm_resource_group.global.name
  scopes              = ["/subscriptions/${var.subscription_id}"]
  description         = "Azure Service Health incident in East US 2, Central US or Global (any service; check whether it affects API Management, Container Apps, networking, DNS, Front Door or Application Gateway)."
  tags                = local.common_tags

  criteria {
    category = "ServiceHealth"
    service_health {
      events    = ["Incident"]
      locations = ["East US 2", "Central US", "Global"]
    }
  }
}

resource "azurerm_monitor_metric_alert" "frontdoor_origin" {
  count               = var.deploy_internet_ingress ? 1 : 0
  name                = "${local.alert_prefix}internet-origin-degraded"
  resource_group_name = azurerm_resource_group.global.name
  scopes              = [azurerm_cdn_frontdoor_profile.lab[0].id]
  description         = "Front Door reports an unhealthy regional origin (App Gateway -> APIM). Traffic shifts to the remaining healthy origin automatically."
  severity            = 2
  frequency           = "PT1M"
  window_size         = "PT5M"
  tags                = local.common_tags

  criteria {
    metric_namespace = "Microsoft.Cdn/profiles"
    metric_name      = "OriginHealthPercentage"
    aggregation      = "Average"
    operator         = "LessThan"
    threshold        = 90
    dimension {
      name     = "Origin"
      operator = "Include"
      values   = ["*"]
    }
  }
}

resource "azurerm_application_insights_standard_web_test" "internet" {
  count                   = var.deploy_internet_ingress ? 1 : 0
  name                    = "avail-internet-health"
  location                = azurerm_resource_group.global.location
  resource_group_name     = azurerm_resource_group.global.name
  application_insights_id = azurerm_application_insights.lab.id
  geo_locations           = ["us-va-ash-azr", "us-il-ch1-azr", "us-tx-sn1-azr", "us-ca-sjc-azr"]
  frequency               = 300
  timeout                 = 30
  enabled                 = true
  retry_enabled           = true
  tags                    = local.common_tags

  request {
    url = "https://${azurerm_cdn_frontdoor_endpoint.api[0].host_name}/health/deep"
  }

  validation_rules {
    expected_status_code = 200
  }

  depends_on = [azurerm_cdn_frontdoor_route.api]
}
