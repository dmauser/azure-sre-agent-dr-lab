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

  criteria {
    query                   = <<-KQL
      ApiProbe_CL
      | where Target == "${each.key}"
      | summarize Total = count(), Failures = countif(Status != 200) by bin(TimeGenerated, 5m)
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
