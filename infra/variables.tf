# ---------------------------------------------------------------------------
# Placeholders are marked <LIKE_THIS>. Real values go in terraform.tfvars
# (see terraform.tfvars.example) — never commit secrets.
# ---------------------------------------------------------------------------

variable "subscription_id" {
  description = "Subscription that hosts the portal."
  type        = string
}

variable "resource_group_name" {
  description = "Resource group for all portal resources (created by this module)."
  type        = string
  default     = "rg-fslx-portal-prd"
}

variable "location" {
  description = "Primary region for the portal components."
  type        = string
  default     = "westeurope"
}

variable "name_prefix" {
  description = "Short prefix used in resource names (lowercase, 3-10 chars)."
  type        = string
  default     = "fslxportal"
}

variable "tags" {
  type = map(string)
  default = {
    service     = "VDI"
    application = "FSLogix Admin Portal"
    owner       = "VDI Platform"
  }
}

# ---------------- Networking (existing hub/spoke resources) ----------------

variable "function_integration_subnet_id" {
  description = "Subnet (/27 or larger, delegated to Microsoft.App/environments) for Function App VNet integration. Must reach the FSLogix storage private endpoints."
  type        = string
}

variable "webapp_integration_subnet_id" {
  description = "Subnet (delegated to Microsoft.Web/serverFarms) for App Service outbound VNet integration."
  type        = string
}

variable "private_endpoint_subnet_id" {
  description = "Subnet for the App Service private endpoint (inbound, internal only)."
  type        = string
}

variable "privatelink_websites_dns_zone_id" {
  description = "Resource ID of the existing privatelink.azurewebsites.net private DNS zone."
  type        = string
}

# ---------------- FSLogix storage (placeholders) ----------------

variable "fslogix_storage" {
  description = <<EOT
FSLogix storage accounts per region. Profile and ODFC containers live in separate shares of the same account.
resource_id is used for RBAC; account_name/shares are passed to the collectors.
EOT
  type = list(object({
    region        = string
    account_name  = string
    resource_id   = string
    profile_share = string
    odfc_share    = string
  }))
  default = [
    {
      region        = "eastus2"
      account_name  = "<STORAGE_ACCOUNT_EUS2>"
      resource_id   = "/subscriptions/<SUB_ID>/resourceGroups/<RG>/providers/Microsoft.Storage/storageAccounts/<STORAGE_ACCOUNT_EUS2>"
      profile_share = "<PROFILE_SHARE_EUS2>"
      odfc_share    = "<ODFC_SHARE_EUS2>"
    },
    {
      region        = "westeurope"
      account_name  = "<STORAGE_ACCOUNT_WEU>"
      resource_id   = "/subscriptions/<SUB_ID>/resourceGroups/<RG>/providers/Microsoft.Storage/storageAccounts/<STORAGE_ACCOUNT_WEU>"
      profile_share = "<PROFILE_SHARE_WEU>"
      odfc_share    = "<ODFC_SHARE_WEU>"
    },
    {
      region        = "southeastasia"
      account_name  = "<STORAGE_ACCOUNT_SEA>"
      resource_id   = "/subscriptions/<SUB_ID>/resourceGroups/<RG>/providers/Microsoft.Storage/storageAccounts/<STORAGE_ACCOUNT_SEA>"
      profile_share = "<PROFILE_SHARE_SEA>"
      odfc_share    = "<ODFC_SHARE_SEA>"
    }
  ]
}

# ---------------- Brokers ----------------

variable "avd_host_pool_ids" {
  description = "Resource IDs of AVD host pools to read user sessions from."
  type        = list(string)
  default     = []
}

variable "vda_scope_ids" {
  description = "Subscriptions or resource groups containing Citrix VDAs / AVD hosts. Collector gets Reader here to map VDA IP -> VM name via Resource Graph."
  type        = list(string)
  default     = []
}

variable "citrix_customer_id" {
  description = "Citrix Cloud customer ID. The API client secret is stored manually in Key Vault as 'citrix-client-secret'."
  type        = string
  default     = "<CITRIX_CUSTOMER_ID>"
}

variable "citrix_client_id" {
  description = "Citrix Cloud API client ID (read-only Monitor access is enough)."
  type        = string
  default     = "<CITRIX_API_CLIENT_ID>"
}

variable "citrix_api_host" {
  description = "Citrix Cloud API host for the customer's control plane region: api.cloud.com (US), api-eu.cloud.com, api-ap-s.cloud.com."
  type        = string
  default     = "api.cloud.com"
}

# ---------------- Access ----------------

variable "portal_reader_group_object_id" {
  description = "Entra group (VDI team) granted the Portal.Reader app role."
  type        = string
}

variable "grant_graph_permission" {
  description = "Grant Microsoft Graph User.Read.All to the collector identity (needs Privileged Role Administrator). Set false if done by the identity team."
  type        = bool
  default     = false
}

# ---------------- Retention / thresholds ----------------

variable "law_retention_days" {
  type    = number
  default = 90
}

variable "inventory_total_retention_days" {
  description = "Total (interactive + long-term) retention for inventory snapshots, for size trends."
  type        = number
  default     = 730
}

variable "stale_days" {
  type    = number
  default = 90
}

variable "oversized_gb" {
  type    = number
  default = 25
}
