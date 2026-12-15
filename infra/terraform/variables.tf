variable "subscription_id" {
  description = "Subscription to deploy the lab into."
  type        = string
}

variable "tenant_id" {
  description = "Entra tenant of the subscription (app registrations are created here). scripts/deploy.ps1 fills it in."
  type        = string
}

variable "prefix" {
  description = "Short lowercase prefix for every resource name (3-8 letters/digits)."
  type        = string
  default     = "drlab"
  validation {
    condition     = can(regex("^[a-z][a-z0-9]{2,7}$", var.prefix))
    error_message = "prefix must be 3-8 lowercase letters/digits, starting with a letter."
  }
}

variable "primary_location" {
  description = "Production region."
  type        = string
  default     = "eastus2"
}

variable "dr_location" {
  description = "Disaster-recovery region. Also hosts the shared (global) monitoring plane and the DR SRE Agent."
  type        = string
  default     = "centralus"
}

variable "onprem_location" {
  description = "Region that simulates the on-premises datacenter (any third region)."
  type        = string
  default     = "westus3"
}

variable "api_hostname" {
  description = "Private FQDN that on-premises clients call. Failover repoints its A record."
  type        = string
  default     = "api.contoso.internal"
}

variable "apim_sku_primary" {
  description = "APIM SKU in the primary region. Developer_1 keeps the lab cheap; Premium_1 for production-like."
  type        = string
  default     = "Developer_1"
}

variable "apim_sku_dr" {
  description = "Initial APIM SKU in the DR region. Developer_1 = pilot light (promote during failover); Premium_1 = warm standby."
  type        = string
  default     = "Developer_1"
}

variable "publisher_email" {
  description = "APIM publisher email."
  type        = string
  default     = "admin@contoso.com"
}

variable "app_image" {
  description = "Container image for orders-api. The default runs apps/orders-api/server.js via node -e (no registry needed)."
  type        = string
  default     = "mcr.microsoft.com/azurelinux/base/nodejs:24.23"
}

variable "app_version_primary" {
  description = "APP_VERSION of the primary backend. S04 (drift) changes the DR one out-of-band."
  type        = string
  default     = "1.0.0"
}

variable "vm_size" {
  description = "Size of the on-premises client/DNS-forwarder VM."
  type        = string
  default     = "Standard_B2s"
}

variable "deploy_sre_agents" {
  description = "Deploy the two Azure SRE Agents (chargeable). False deploys only the workload."
  type        = bool
  default     = true
}

variable "sre_agent_mode" {
  description = "Review = every action needs human approval (recommended); ReadOnly = investigate only."
  type        = string
  default     = "Review"
  validation {
    condition     = contains(["ReadOnly", "Review", "Autonomous"], var.sre_agent_mode)
    error_message = "sre_agent_mode must be ReadOnly, Review or Autonomous."
  }
}

variable "deploy_chaos" {
  description = "Deploy the Chaos Studio experiment for S01 (an NSG deny on the primary APIM subnet). Scripts provide a fallback."
  type        = bool
  default     = true
}

variable "probe_interval_seconds" {
  description = "How often the on-premises probe calls the API."
  type        = number
  default     = 30
}

variable "zone_redundant" {
  description = "Make the regional Container Apps environments zone-redundant. Toggling it RECREATES them (create-time only). App Gateway v2 and its Standard public IP are already zone-redundant by platform default (no zones pinned). APIM zone redundancy needs the Premium tier and is not covered. See docs/scenarios/09-zone-resilience-review.md."
  type        = bool
  default     = false
}

variable "deploy_internet_ingress" {
  description = "Internet path: Azure Front Door (global) -> Application Gateway per region -> internal APIM."
  type        = bool
  default     = true
}

variable "agw_sku" {
  description = "Application Gateway SKU per region (Standard_v2, or WAF_v2 for production)."
  type        = string
  default     = "Standard_v2"
  validation {
    condition     = contains(["Standard_v2", "WAF_v2"], var.agw_sku)
    error_message = "agw_sku must be Standard_v2 or WAF_v2."
  }
}

variable "frontdoor_sku" {
  description = "Azure Front Door SKU (Standard_AzureFrontDoor or Premium_AzureFrontDoor)."
  type        = string
  default     = "Standard_AzureFrontDoor"
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default = {
    workload        = "sre-agent-dr-lab"
    purpose         = "demo"
    CostControl     = "Ignore"
    SecurityControl = "Ignore"
  }
}
