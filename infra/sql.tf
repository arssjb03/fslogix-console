# ---------------------------------------------------------------------------
# Azure SQL - containers, owners, exceptions, activity log (schema: sql/01-schema.sql)
# ---------------------------------------------------------------------------
resource "azurerm_mssql_server" "this" {
  name                          = "sql-${var.name_prefix}-${random_string.suffix.result}"
  resource_group_name           = azurerm_resource_group.this.name
  location                      = azurerm_resource_group.this.location
  version                       = "12.0"
  minimum_tls_version           = "1.2"
  public_network_access_enabled = false
  tags                          = var.tags

  azuread_administrator {
    login_username              = var.sql_admin_group_name
    object_id                   = var.sql_admin_group_object_id
    azuread_authentication_only = true # no SQL logins, so no database password exists
  }
}

resource "azurerm_mssql_database" "this" {
  name                 = "sqldb-${var.name_prefix}"
  server_id            = azurerm_mssql_server.this.id
  sku_name             = var.sql_sku
  max_size_gb          = 10
  storage_account_type = "Local"
  tags                 = var.tags

  short_term_retention_policy {
    retention_days = 7
  }

  lifecycle {
    prevent_destroy = true # the activity log cannot be rebuilt
  }
}

resource "azurerm_private_endpoint" "sql" {
  name                = "pe-${azurerm_mssql_server.this.name}"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  subnet_id           = var.private_endpoint_subnet_id
  tags                = var.tags

  private_service_connection {
    name                           = "psc-${azurerm_mssql_server.this.name}"
    private_connection_resource_id = azurerm_mssql_server.this.id
    subresource_names              = ["sqlServer"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "default"
    private_dns_zone_ids = [var.privatelink_sql_dns_zone_id]
  }
}

data "azuread_service_principal" "webapp" {
  object_id = azurerm_linux_web_app.portal.identity[0].principal_id
}
