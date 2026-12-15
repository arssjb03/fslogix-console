output "resource_group" {
  value = azurerm_resource_group.this.name
}

output "function_app_name" {
  value = azurerm_function_app_flex_consumption.collector.name
}

output "web_app_name" {
  value = azurerm_linux_web_app.portal.name
}

output "web_app_internal_url" {
  description = "Resolves to the private endpoint from the corporate network."
  value       = "https://${azurerm_linux_web_app.portal.default_hostname}"
}

output "key_vault_name" {
  value = azurerm_key_vault.this.name
}

output "log_analytics_workspace_id" {
  value = azurerm_log_analytics_workspace.this.workspace_id
}

output "fslogix_events_dcr_id" {
  description = "Associate with the Citrix machine catalogs (Azure Policy)."
  value       = azurerm_monitor_data_collection_rule.fslogix_events.id
}

output "collector_identity_principal_id" {
  value = azurerm_user_assigned_identity.collector.principal_id
}

output "agent_dcr_id" {
  description = "Associate with the Citrix machine catalogs (Azure Policy)."
  value       = azapi_resource.agent_dcr.id
}

output "sql_server" {
  value = azurerm_mssql_server.this.fully_qualified_domain_name
}

output "sql_database" {
  value = azurerm_mssql_database.this.name
}

output "entra_app_id" {
  value = azuread_application.portal.client_id
}

# Database users are created from the client ID, so the server needs no directory permissions.
output "database_users" {
  value = {
    (azurerm_user_assigned_identity.collector.name) = { client_id = azurerm_user_assigned_identity.collector.client_id, roles = ["collector", "purge_job"] }
    (azurerm_linux_web_app.portal.name)             = { client_id = data.azuread_service_principal.webapp.client_id, roles = ["portal_app"] }
  }
}

output "storage_shares" {
  value = flatten([for s in var.fslogix_storage : [
    { region = s.region, account = s.account_name, share = s.profile_share, type = "Profile" },
    { region = s.region, account = s.account_name, share = s.odfc_share, type = "ODFC" }
  ]])
}
