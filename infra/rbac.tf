# ---------------------------------------------------------------------------
# Collector identity — least privilege, read-only everywhere except ingestion
# ---------------------------------------------------------------------------

# Function host storage (deployment package + runtime state)
resource "azurerm_role_assignment" "collector_func_blob" {
  scope                = azurerm_storage_account.func.id
  role_definition_name = "Storage Blob Data Owner"
  principal_id         = azurerm_user_assigned_identity.collector.principal_id
}

resource "azurerm_role_assignment" "collector_func_queue" {
  scope                = azurerm_storage_account.func.id
  role_definition_name = "Storage Queue Data Contributor"
  principal_id         = azurerm_user_assigned_identity.collector.principal_id
}

resource "azurerm_role_assignment" "collector_func_table" {
  scope                = azurerm_storage_account.func.id
  role_definition_name = "Storage Table Data Contributor"
  principal_id         = azurerm_user_assigned_identity.collector.principal_id
}

# Read FSLogix shares (List Handles / List Files) via OAuth with backup intent.
# Read-only: cannot write, delete or close handles. Phase 2 will add a separate identity.
resource "azurerm_role_assignment" "collector_fslogix_read" {
  for_each             = { for s in var.fslogix_storage : s.account_name => s }
  scope                = each.value.resource_id
  role_definition_name = "Storage File Data Privileged Reader"
  principal_id         = azurerm_user_assigned_identity.collector.principal_id
}

# Ingest into the custom tables
resource "azurerm_role_assignment" "collector_dcr_publish" {
  scope                = azurerm_monitor_data_collection_rule.ingest.id
  role_definition_name = "Monitoring Metrics Publisher"
  principal_id         = azurerm_user_assigned_identity.collector.principal_id
}

# Read latest inventory SIDs for the identity lookup
resource "azurerm_role_assignment" "collector_law_read" {
  scope                = azurerm_log_analytics_workspace.this.id
  role_definition_name = "Log Analytics Reader"
  principal_id         = azurerm_user_assigned_identity.collector.principal_id
}

# Citrix API secret
resource "azurerm_role_assignment" "collector_kv" {
  scope                = azurerm_key_vault.this.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.collector.principal_id
}

# AVD user sessions
resource "azurerm_role_assignment" "collector_avd" {
  for_each             = toset(var.avd_host_pool_ids)
  scope                = each.value
  role_definition_name = "Desktop Virtualization Reader"
  principal_id         = azurerm_user_assigned_identity.collector.principal_id
}

# VDA IP -> VM name lookup (Resource Graph)
resource "azurerm_role_assignment" "collector_vda_reader" {
  for_each             = toset(var.vda_scope_ids)
  scope                = each.value
  role_definition_name = "Reader"
  principal_id         = azurerm_user_assigned_identity.collector.principal_id
}

# Microsoft Graph User.Read.All (application) for SID -> user resolution
data "azuread_service_principal" "msgraph" {
  count     = var.grant_graph_permission ? 1 : 0
  client_id = "00000003-0000-0000-c000-000000000000"
}

resource "azuread_app_role_assignment" "collector_graph" {
  count               = var.grant_graph_permission ? 1 : 0
  app_role_id         = data.azuread_service_principal.msgraph[0].app_role_ids["User.Read.All"]
  principal_object_id = azurerm_user_assigned_identity.collector.principal_id
  resource_object_id  = data.azuread_service_principal.msgraph[0].object_id
}

# ---------------------------------------------------------------------------
# Web app identity — query Log Analytics only
# ---------------------------------------------------------------------------
resource "azurerm_role_assignment" "webapp_law_read" {
  scope                = azurerm_log_analytics_workspace.this.id
  role_definition_name = "Log Analytics Reader"
  principal_id         = azurerm_linux_web_app.portal.identity[0].principal_id
}
