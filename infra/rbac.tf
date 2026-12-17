# ---------------------------------------------------------------------------
# Collector identity — least privilege, read-only everywhere except the console database.
# Database roles are granted by deploy.ps1, see the database_users output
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
# Read-only: cannot write, delete or close handles. Release 2 adds a separate identity for the actions.
resource "azurerm_role_assignment" "collector_fslogix_read" {
  for_each             = { for s in var.fslogix_storage : s.account_name => s }
  scope                = each.value.resource_id
  role_definition_name = "Storage File Data Privileged Reader"
  principal_id         = azurerm_user_assigned_identity.collector.principal_id
}

# Read what the VDA agents reported
resource "azurerm_role_assignment" "collector_law_read" {
  scope                = azurerm_log_analytics_workspace.this.id
  role_definition_name = "Log Analytics Reader"
  principal_id         = azurerm_user_assigned_identity.collector.principal_id
}

# Which VDAs should be running, with IPs and tags (Resource Graph)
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
# Web app identity - reads Log Analytics and Azure Monitor metrics, SQL role portal_app.
# It has no access to the FSLogix files, in any release.
# ---------------------------------------------------------------------------
resource "azurerm_role_assignment" "webapp_law_read" {
  scope                = azurerm_log_analytics_workspace.this.id
  role_definition_name = "Log Analytics Reader"
  principal_id         = azurerm_linux_web_app.portal.identity[0].principal_id
}

# F1.4: capacity, IOPS, latency and throttling of each share. Reads metrics and settings, never file data or keys.
resource "azurerm_role_assignment" "webapp_storage_metrics" {
  for_each             = { for s in var.fslogix_storage : s.account_name => s }
  scope                = each.value.resource_id
  role_definition_name = "Monitoring Reader"
  principal_id         = azurerm_linux_web_app.portal.identity[0].principal_id
}
