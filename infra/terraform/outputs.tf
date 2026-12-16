# Output names are a contract with scripts/ (see scripts/lib/common.ps1 Get-TfOutputs).

output "subscription_id" { value = var.subscription_id }
output "tenant_id" { value = local.tenant_id }
output "prefix" { value = var.prefix }
output "suffix" { value = local.s }

output "rg_global" { value = azurerm_resource_group.global.name }
output "rg_primary" { value = azurerm_resource_group.region["primary"].name }
output "rg_dr" { value = azurerm_resource_group.region["dr"].name }
output "rg_onprem" { value = azurerm_resource_group.onprem.name }

output "api_hostname" { value = var.api_hostname }
output "dns_zone_name" { value = azurerm_private_dns_zone.api.name }
output "dns_record_name" { value = azurerm_private_dns_a_record.api.name }

output "apim_primary_name" { value = azurerm_api_management.region["primary"].name }
output "apim_dr_name" { value = azurerm_api_management.region["dr"].name }
output "apim_primary_private_ip" { value = azurerm_api_management.region["primary"].private_ip_addresses[0] }
output "apim_dr_private_ip" { value = azurerm_api_management.region["dr"].private_ip_addresses[0] }
output "apim_primary_nsg" { value = azurerm_network_security_group.apim["primary"].name }
output "apim_dr_nsg" { value = azurerm_network_security_group.apim["dr"].name }

output "aca_app_name" { value = "orders-api" }
output "aca_primary_fqdn" { value = azurerm_container_app.orders["primary"].ingress[0].fqdn }
output "aca_dr_fqdn" { value = azurerm_container_app.orders["dr"].ingress[0].fqdn }

output "frontdoor_profile_name" { value = var.deploy_internet_ingress ? azurerm_cdn_frontdoor_profile.lab[0].name : "" }
output "frontdoor_endpoint_hostname" { value = var.deploy_internet_ingress ? azurerm_cdn_frontdoor_endpoint.api[0].host_name : "" }
output "frontdoor_origin_group_name" { value = var.deploy_internet_ingress ? azurerm_cdn_frontdoor_origin_group.apim[0].name : "" }
output "agw_primary_name" { value = var.deploy_internet_ingress ? azurerm_application_gateway.region["primary"].name : "" }
output "agw_dr_name" { value = var.deploy_internet_ingress ? azurerm_application_gateway.region["dr"].name : "" }
output "agw_primary_fqdn" { value = var.deploy_internet_ingress ? azurerm_public_ip.agw["primary"].fqdn : "" }
output "agw_dr_fqdn" { value = var.deploy_internet_ingress ? azurerm_public_ip.agw["dr"].fqdn : "" }
output "agw_primary_nsg" { value = var.deploy_internet_ingress ? azurerm_network_security_group.agw["primary"].name : "" }
output "agw_dr_nsg" { value = var.deploy_internet_ingress ? azurerm_network_security_group.agw["dr"].name : "" }

output "onprem_vnet_name" { value = azurerm_virtual_network.onprem.name }
output "primary_vnet_name" { value = azurerm_virtual_network.region["primary"].name }
output "dr_vnet_name" { value = azurerm_virtual_network.region["dr"].name }
output "peering_onprem_to_primary" { value = azurerm_virtual_network_peering.onprem_to_region["primary"].name }
output "peering_primary_to_onprem" { value = azurerm_virtual_network_peering.region_to_onprem["primary"].name }
output "onprem_vm_name" { value = azurerm_linux_virtual_machine.onprem.name }
output "onprem_vm_id" { value = azurerm_linux_virtual_machine.onprem.id }

output "law_id" { value = azurerm_log_analytics_workspace.lab.id }
output "law_name" { value = azurerm_log_analytics_workspace.lab.name }
output "law_customer_id" { value = azurerm_log_analytics_workspace.lab.workspace_id }
output "appinsights_id" { value = azurerm_application_insights.lab.id }
output "appinsights_name" { value = azurerm_application_insights.lab.name }
output "appinsights_app_id" { value = azurerm_application_insights.lab.app_id }
output "appinsights_connection_string" {
  value     = azurerm_application_insights.lab.connection_string
  sensitive = true
}
output "dce_ingest_endpoint" { value = azurerm_monitor_data_collection_endpoint.lab.logs_ingestion_endpoint }
output "dcr_immutable_id" { value = azurerm_monitor_data_collection_rule.lab.immutable_id }
output "dcr_id" { value = azurerm_monitor_data_collection_rule.lab.id }

output "key_vault_name" { value = azurerm_key_vault.lab.name }
output "api_ca_pem" { value = local.api_cert_pem }

output "api_client_id" { value = azuread_application.api.client_id }
output "api_audience" { value = "api://${azuread_application.api.client_id}" }
output "client_app_id" { value = azuread_application.client.client_id }
output "client_app_secret" {
  value     = azuread_application_password.client.value
  sensitive = true
}

output "chaos_experiment_name" { value = var.deploy_chaos ? azapi_resource.chaos_experiment[0].name : "" }
output "chaos_experiment_id" { value = var.deploy_chaos ? azapi_resource.chaos_experiment[0].id : "" }

output "sre_ops_agent_name" { value = var.deploy_sre_agents ? azapi_resource.sre_agent["ops"].name : "" }
output "sre_ops_agent_id" { value = var.deploy_sre_agents ? azapi_resource.sre_agent["ops"].id : "" }
output "sre_ops_agent_endpoint" { value = var.deploy_sre_agents ? azapi_resource.sre_agent["ops"].output.properties.agentEndpoint : "" }
output "sre_ops_principal_id" { value = var.deploy_sre_agents ? azurerm_user_assigned_identity.sre["ops"].principal_id : "" }
output "sre_ops_system_principal_id" { value = var.deploy_sre_agents ? azapi_resource.sre_agent["ops"].identity[0].principal_id : "" }
output "sre_dr_agent_name" { value = var.deploy_sre_agents ? azapi_resource.sre_agent["dr"].name : "" }
output "sre_dr_agent_id" { value = var.deploy_sre_agents ? azapi_resource.sre_agent["dr"].id : "" }
output "sre_dr_agent_endpoint" { value = var.deploy_sre_agents ? azapi_resource.sre_agent["dr"].output.properties.agentEndpoint : "" }
output "sre_dr_principal_id" { value = var.deploy_sre_agents ? azurerm_user_assigned_identity.sre["dr"].principal_id : "" }
output "sre_smoke_test_role_name" { value = var.deploy_sre_agents ? azurerm_role_definition.sre_smoke_test[0].name : "" }
output "sre_ops_uami_id" { value = var.deploy_sre_agents ? azurerm_user_assigned_identity.sre["ops"].id : "" }
output "sre_dr_uami_id" { value = var.deploy_sre_agents ? azurerm_user_assigned_identity.sre["dr"].id : "" }
output "sre_dr_system_principal_id" { value = var.deploy_sre_agents ? azapi_resource.sre_agent["dr"].identity[0].principal_id : "" }
output "client_secret_kv_name" { value = azurerm_key_vault_secret.orders_client.name }
output "client_secret_expires_on" { value = azuread_application_password.client.end_date }
