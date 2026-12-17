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
  description = "Used in every resource name, for example e3-cx-prd-fslogix. Lowercase letters, digits and hyphens."
  type        = string
  default     = "fslxportal"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,38}[a-z0-9]$", var.name_prefix))
    error_message = "3 to 40 characters: lowercase letters, digits and hyphens, starting with a letter."
  }
}

variable "tags" {
  type = map(string)
  default = {
    service     = "VDI"
    application = "FSLogix Console"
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
resource_id is used for RBAC; account_name/shares are loaded into the database by deploy.ps1.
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

# ---------------- VDAs ----------------

variable "vda_scope_ids" {
  description = "Subscriptions or resource groups that contain Citrix VDAs, and only those. Every running VM here is expected to report."
  type        = list(string)
  default     = []
}

variable "machine_catalog_tag" {
  description = "VM tag that holds the Citrix machine catalog name. Without the tag the resource group name is shown."
  type        = string
  default     = "MachineCatalog"
}

variable "allowed_client_ips" {
  description = "Known non-VDA clients of the FSLogix shares (backup servers, jump hosts). Their handles are ignored."
  type        = list(string)
  default     = []
}

variable "inventory_hours_utc" {
  description = "Hour (UTC) in which each region's shares are listed. Pick the local night. Keys match fslogix_storage.region."
  type        = map(number)
  default     = { westeurope = 1, eastus2 = 7, southeastasia = 18 }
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

# ---------------- Database ----------------

variable "sql_admin_group_name" {
  description = "Entra group that administers the database. The server accepts Entra sign-in only."
  type        = string
}

variable "sql_admin_group_object_id" {
  type = string
}

variable "sql_sku" {
  type    = string
  default = "S1"
}

variable "privatelink_sql_dns_zone_id" {
  description = "Resource ID of the existing privatelink.database.windows.net private DNS zone."
  type        = string
}

# ---------------- Retention ----------------
# Thresholds (stale days, sizes) and the SQL retention periods are rows in cfg.Setting and cfg.Retention.

variable "history_days" {
  description = "Retention of the agent tables and the Event table in Log Analytics."
  type        = number
  default     = 30
  validation {
    condition     = var.history_days >= 4 && var.history_days <= 730
    error_message = "Between 4 and 730 days. Up to 31 days are included in the ingestion price."
  }
}
