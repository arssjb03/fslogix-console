data "azurerm_client_config" "current" {}

resource "random_string" "suffix" {
  length  = 5
  upper   = false
  special = false
}

# ---------------------------------------------------------------------------
# Identity used by every collector function
# ---------------------------------------------------------------------------
resource "azurerm_user_assigned_identity" "collector" {
  name                = "id-${var.name_prefix}-collector"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  tags                = var.tags
}

# ---------------------------------------------------------------------------
# Key Vault (RBAC) - holds only the Easy Auth client secret of the web app.
# The value is created by deploy.ps1 and never enters Terraform state.
# ---------------------------------------------------------------------------
resource "azurerm_key_vault" "this" {
  name                          = "kv-${var.name_prefix}-${random_string.suffix.result}"
  resource_group_name           = azurerm_resource_group.this.name
  location                      = azurerm_resource_group.this.location
  tenant_id                     = data.azurerm_client_config.current.tenant_id
  sku_name                      = "standard"
  rbac_authorization_enabled    = true
  purge_protection_enabled      = true
  soft_delete_retention_days    = 30
  public_network_access_enabled = true # tighten with a private endpoint once networking is confirmed
  tags                          = var.tags
}

# ---------------------------------------------------------------------------
# Function App host storage (deployment package container, identity-based)
# ---------------------------------------------------------------------------
resource "azurerm_storage_account" "func" {
  name                            = substr("st${var.name_prefix}fn${random_string.suffix.result}", 0, 24)
  resource_group_name             = azurerm_resource_group.this.name
  location                        = azurerm_resource_group.this.location
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  min_tls_version                 = "TLS1_2"
  shared_access_key_enabled       = false
  allow_nested_items_to_be_public = false
  default_to_oauth_authentication = true
  tags                            = var.tags
}

resource "azurerm_storage_container" "deploy" {
  name                  = "deploymentpackage"
  storage_account_id    = azurerm_storage_account.func.id
  container_access_type = "private"
}

resource "azurerm_application_insights" "func" {
  name                = "appi-${var.name_prefix}"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  workspace_id        = azurerm_log_analytics_workspace.this.id
  application_type    = "web"
  tags                = var.tags
}

resource "azurerm_service_plan" "func" {
  name                = "asp-${var.name_prefix}-func"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  os_type             = "Linux"
  sku_name            = "FC1"
  tags                = var.tags
}

resource "azurerm_function_app_flex_consumption" "collector" {
  name                = "func-${var.name_prefix}-${random_string.suffix.result}"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  service_plan_id     = azurerm_service_plan.func.id

  storage_container_type            = "blobContainer"
  storage_container_endpoint        = "${azurerm_storage_account.func.primary_blob_endpoint}${azurerm_storage_container.deploy.name}"
  storage_authentication_type       = "UserAssignedIdentity"
  storage_user_assigned_identity_id = azurerm_user_assigned_identity.collector.id

  runtime_name           = "powershell"
  runtime_version        = "7.4"
  maximum_instance_count = 40
  instance_memory_in_mb  = 2048

  virtual_network_subnet_id     = var.function_integration_subnet_id
  public_network_access_enabled = false
  https_only                    = true

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.collector.id]
  }

  site_config {
    application_insights_connection_string = azurerm_application_insights.func.connection_string
  }

  app_settings = {
    AzureWebJobsStorage__accountName = azurerm_storage_account.func.name
    AzureWebJobsStorage__credential  = "managedidentity"
    AzureWebJobsStorage__clientId    = azurerm_user_assigned_identity.collector.client_id

    FSLX_MI_CLIENT_ID       = azurerm_user_assigned_identity.collector.client_id
    FSLX_LAW_WORKSPACE_ID   = azurerm_log_analytics_workspace.this.workspace_id
    FSLX_SQL_SERVER         = azurerm_mssql_server.this.fully_qualified_domain_name
    FSLX_SQL_DATABASE       = azurerm_mssql_database.this.name
    FSLX_VDA_SCOPES         = jsonencode(var.vda_scope_ids)
    FSLX_CATALOG_TAG        = var.machine_catalog_tag
    FSLX_INVENTORY_HOURS    = jsonencode(var.inventory_hours_utc)
    FSLX_ALLOWED_CLIENT_IPS = join(",", var.allowed_client_ips)
  }

  tags = var.tags
}
