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
  description = "Associate with VDA catalogs / AVD host pools (Azure Policy)."
  value       = azurerm_monitor_data_collection_rule.fslogix_events.id
}

output "collector_identity_principal_id" {
  value = azurerm_user_assigned_identity.collector.principal_id
}
