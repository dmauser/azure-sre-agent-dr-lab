# -----------------------------------------------------------------------------
# Simulated on-premises datacenter: one Ubuntu VM (no public IP) that plays
# both the on-prem DNS forwarder and the API consumer. Reach it with
# `az vm run-command invoke`. Its system-assigned managed identity
#   - holds the Orders.Read app role (identity.tf) -> calls the API, no secret
#   - holds Monitoring Metrics Publisher on the DCR -> writes ApiProbe_CL
#   - holds Key Vault Secrets User on orders-client-secret -> client-app probe (S10)
# -----------------------------------------------------------------------------

# User-assigned (not system-assigned) so the app role and DCR permission exist
# BEFORE the VM boots: managed-identity tokens are cached for hours, and a first
# token minted without the Orders.Read role would keep returning 401.
resource "azurerm_user_assigned_identity" "onprem" {
  name                = "id-${var.prefix}-onprem-client"
  location            = azurerm_resource_group.onprem.location
  resource_group_name = azurerm_resource_group.onprem.name
  tags                = local.common_tags
}

resource "tls_private_key" "onprem" {
  algorithm = "RSA"
  rsa_bits  = 4096
}

resource "azurerm_network_interface" "onprem" {
  name                = "nic-${var.prefix}-onprem"
  location            = azurerm_resource_group.onprem.location
  resource_group_name = azurerm_resource_group.onprem.name
  tags                = local.common_tags

  ip_configuration {
    name                          = "ipconfig1"
    subnet_id                     = azurerm_subnet.onprem_vm.id
    private_ip_address_allocation = "Dynamic"
  }
}

resource "azurerm_linux_virtual_machine" "onprem" {
  name                  = "vm-${var.prefix}-onprem"
  location              = azurerm_resource_group.onprem.location
  resource_group_name   = azurerm_resource_group.onprem.name
  size                  = var.vm_size
  admin_username        = "labadmin"
  network_interface_ids = [azurerm_network_interface.onprem.id]
  tags                  = local.common_tags

  # Key is never output; access is through Run Command only.
  admin_ssh_key {
    username   = "labadmin"
    public_key = tls_private_key.onprem.public_key_openssh
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Standard_LRS"
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "ubuntu-24_04-lts"
    sku       = "server"
    version   = "latest"
  }

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.onprem.id]
  }

  boot_diagnostics {}

  custom_data = base64encode(templatefile("${path.module}/files/cloud-init.yaml.tftpl", {
    probe_interval    = var.probe_interval_seconds
    zone_name         = local.zone_name
    resolver_ips      = join(" ", [local.resolver_ips["primary"], local.resolver_ips["dr"]])
    ca_pem_b64        = base64encode(local.api_cert_pem)
    api_hostname      = var.api_hostname
    api_audience      = "api://${azuread_application.api.client_id}"
    internet_hostname = var.deploy_internet_ingress ? azurerm_cdn_frontdoor_endpoint.api[0].host_name : ""
    dce_endpoint      = azurerm_monitor_data_collection_endpoint.lab.logs_ingestion_endpoint
    dcr_immutable_id  = azurerm_monitor_data_collection_rule.lab.immutable_id
    client_id         = azurerm_user_assigned_identity.onprem.client_id
    probe_b64         = base64encode(replace(file("${path.module}/files/probe.sh"), "\r\n", "\n"))
  }))

  depends_on = [
    azurerm_virtual_network_peering.onprem_to_region,
    azurerm_virtual_network_peering.region_to_onprem,
    azuread_app_role_assignment.onprem_vm,
    azurerm_role_assignment.onprem_dcr,
    time_sleep.onprem_identity,
  ]
}

# Gateway smoke-test helper (/opt/lab/smoke.sh <gateway-ip>) used by the SRE agents and failover.ps1.
# Installed with a managed run command (not cloud-init) so changing it never recreates the VM, and so
# agents can run a single argument-only command instead of an inline script with tokens and quoting.
resource "azurerm_virtual_machine_run_command" "onprem_smoke" {
  name               = "install-smoke-sh"
  location           = azurerm_linux_virtual_machine.onprem.location
  virtual_machine_id = azurerm_linux_virtual_machine.onprem.id
  tags               = local.common_tags

  source {
    script = "mkdir -p /opt/lab && echo '${base64encode(replace(file("${path.module}/files/smoke.sh"), "\r\n", "\n"))}' | base64 -d > /opt/lab/smoke.sh && chmod 0755 /opt/lab/smoke.sh && echo installed"
  }
}

resource "time_sleep" "onprem_identity" {
  depends_on      = [azuread_app_role_assignment.onprem_vm, azurerm_role_assignment.onprem_dcr]
  create_duration = "120s"
}

resource "azurerm_role_assignment" "onprem_dcr" {
  scope                = azurerm_monitor_data_collection_rule.lab.id
  role_definition_name = "Monitoring Metrics Publisher"
  principal_id         = azurerm_user_assigned_identity.onprem.principal_id
}

# Client-app probe (S10): exercises the orders-client app registration (Key Vault secret ->
# client-credentials token -> API) on its own systemd timer, writing ApiProbe_CL rows with
# Target=client-app. A managed run command (like smoke.sh) so adding or changing it never
# recreates the VM.
locals {
  client_probe_env = join("\n", [
    "TENANT_ID=${local.tenant_id}",
    "CLIENT_APP_ID=${azuread_application.client.client_id}",
    "KV_NAME=${azurerm_key_vault.lab.name}",
    "KV_SECRET_NAME=${azurerm_key_vault_secret.orders_client.name}",
    ""
  ])
  client_probe_service = join("\n", [
    "[Unit]", "Description=Orders API client-app probe (app registration: Key Vault secret -> Entra token -> API)", "After=network-online.target",
    "[Service]", "Type=oneshot", "ExecStart=/opt/lab/client-probe.sh", ""
  ])
  client_probe_timer = join("\n", [
    "[Unit]", "Description=Run the client-app probe every ${var.probe_interval_seconds}s",
    "[Timer]", "OnBootSec=90", "OnUnitActiveSec=${var.probe_interval_seconds}", "AccuracySec=1",
    "[Install]", "WantedBy=timers.target", ""
  ])
}

resource "azurerm_virtual_machine_run_command" "onprem_client_probe" {
  name               = "install-client-probe"
  location           = azurerm_linux_virtual_machine.onprem.location
  virtual_machine_id = azurerm_linux_virtual_machine.onprem.id
  tags               = local.common_tags

  source {
    script = join(" && ", [
      "mkdir -p /opt/lab /etc/lab",
      "echo '${base64encode(local.client_probe_env)}' | base64 -d > /etc/lab/client-probe.env",
      "echo '${base64encode(replace(file("${path.module}/files/client-probe.sh"), "\r\n", "\n"))}' | base64 -d > /opt/lab/client-probe.sh",
      "chmod 0755 /opt/lab/client-probe.sh",
      "echo '${base64encode(local.client_probe_service)}' | base64 -d > /etc/systemd/system/client-probe.service",
      "echo '${base64encode(local.client_probe_timer)}' | base64 -d > /etc/systemd/system/client-probe.timer",
      "systemctl daemon-reload",
      "systemctl enable --now client-probe.timer",
      "echo installed",
    ])
  }

  depends_on = [azurerm_role_assignment.onprem_kv_secret]
}
