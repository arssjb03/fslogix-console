resource "azurerm_resource_group" "this" {
  name     = var.resource_group_name
  location = var.location
  tags     = var.tags
}

resource "azurerm_log_analytics_workspace" "this" {
  name                = "law-${var.name_prefix}"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  sku                 = "PerGB2018"
  retention_in_days   = var.law_retention_days
  tags                = var.tags
}

# ---------------------------------------------------------------------------
# Custom tables written by the collectors (Logs Ingestion API)
# ---------------------------------------------------------------------------
locals {
  custom_tables = {
    FSLx_Handles = [
      { name = "TimeGenerated", type = "datetime" },
      { name = "Region", type = "string" },
      { name = "StorageAccount", type = "string" },
      { name = "Share", type = "string" },
      { name = "ContainerType", type = "string" },
      { name = "Path", type = "string" },
      { name = "UserFolder", type = "string" },
      { name = "UserSid", type = "string" },
      { name = "UserSam", type = "string" },
      { name = "HandleId", type = "string" },
      { name = "SessionId", type = "string" },
      { name = "ClientIp", type = "string" },
      { name = "ClientName", type = "string" },
      { name = "HostName", type = "string" },
      { name = "OpenTime", type = "datetime" },
      { name = "LastReconnectTime", type = "datetime" },
      { name = "RunId", type = "string" }
    ]
    FSLx_Sessions = [
      { name = "TimeGenerated", type = "datetime" },
      { name = "Broker", type = "string" },
      { name = "SessionKey", type = "string" },
      { name = "SessionState", type = "string" },
      { name = "UserSam", type = "string" },
      { name = "UserDomain", type = "string" },
      { name = "UserUpn", type = "string" },
      { name = "UserSid", type = "string" },
      { name = "HostName", type = "string" },
      { name = "HostIp", type = "string" },
      { name = "Pool", type = "string" },
      { name = "StartTime", type = "datetime" },
      { name = "RunId", type = "string" }
    ]
    FSLx_Inventory = [
      { name = "TimeGenerated", type = "datetime" },
      { name = "Region", type = "string" },
      { name = "StorageAccount", type = "string" },
      { name = "Share", type = "string" },
      { name = "ContainerType", type = "string" },
      { name = "UserFolder", type = "string" },
      { name = "UserSid", type = "string" },
      { name = "UserSam", type = "string" },
      { name = "FileName", type = "string" },
      { name = "IsContainer", type = "boolean" },
      { name = "SizeBytes", type = "long" },
      { name = "CreationTime", type = "datetime" },
      { name = "LastWriteTime", type = "datetime" },
      { name = "RunId", type = "string" }
    ]
    FSLx_Identity = [
      { name = "TimeGenerated", type = "datetime" },
      { name = "UserSid", type = "string" },
      { name = "Found", type = "boolean" },
      { name = "UserPrincipalName", type = "string" },
      { name = "DisplayName", type = "string" },
      { name = "SamAccountName", type = "string" },
      { name = "AccountEnabled", type = "boolean" },
      { name = "Source", type = "string" },
      { name = "RunId", type = "string" }
    ]
  }
}

resource "azapi_resource" "custom_table" {
  for_each  = local.custom_tables
  type      = "Microsoft.OperationalInsights/workspaces/tables@2022-10-01"
  name      = "${each.key}_CL"
  parent_id = azurerm_log_analytics_workspace.this.id

  body = {
    properties = {
      plan                 = "Analytics"
      retentionInDays      = var.law_retention_days
      totalRetentionInDays = each.key == "FSLx_Inventory" ? var.inventory_total_retention_days : var.law_retention_days
      schema = {
        name    = "${each.key}_CL"
        columns = each.value
      }
    }
  }
}

# ---------------------------------------------------------------------------
# Data collection endpoint + rule for the collectors (Logs Ingestion API)
# ---------------------------------------------------------------------------
resource "azurerm_monitor_data_collection_endpoint" "ingest" {
  name                          = "dce-${var.name_prefix}"
  resource_group_name           = azurerm_resource_group.this.name
  location                      = azurerm_resource_group.this.location
  public_network_access_enabled = true # collectors use Entra auth; switch to AMPLS later if required
  tags                          = var.tags
}

resource "azurerm_monitor_data_collection_rule" "ingest" {
  name                        = "dcr-${var.name_prefix}-ingest"
  resource_group_name         = azurerm_resource_group.this.name
  location                    = azurerm_resource_group.this.location
  data_collection_endpoint_id = azurerm_monitor_data_collection_endpoint.ingest.id
  tags                        = var.tags

  destinations {
    log_analytics {
      workspace_resource_id = azurerm_log_analytics_workspace.this.id
      name                  = "law"
    }
  }

  dynamic "stream_declaration" {
    for_each = local.custom_tables
    content {
      stream_name = "Custom-${stream_declaration.key}"
      dynamic "column" {
        for_each = stream_declaration.value
        content {
          name = column.value.name
          type = column.value.type
        }
      }
    }
  }

  dynamic "data_flow" {
    for_each = local.custom_tables
    content {
      streams       = ["Custom-${data_flow.key}"]
      destinations  = ["law"]
      output_stream = "Custom-${data_flow.key}_CL"
      transform_kql = "source"
    }
  }

  depends_on = [azapi_resource.custom_table]
}

# ---------------------------------------------------------------------------
# FSLogix event log collection from VDAs / session hosts (Azure Monitor Agent)
# Associate this DCR with the VDA machine catalogs via Azure Policy
# (built-in "Configure Windows machines to be associated with a DCR").
# ---------------------------------------------------------------------------
resource "azurerm_monitor_data_collection_rule" "fslogix_events" {
  name                = "dcr-${var.name_prefix}-fslogix-events"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  kind                = "Windows"
  tags                = var.tags

  destinations {
    log_analytics {
      workspace_resource_id = azurerm_log_analytics_workspace.this.id
      name                  = "law"
    }
  }

  data_sources {
    windows_event_log {
      name    = "fslogix"
      streams = ["Microsoft-Event"]
      x_path_queries = [
        "Microsoft-FSLogix-Apps/Operational!*",
        "Microsoft-FSLogix-Apps/Admin!*",
        "Microsoft-FSLogix-CloudCache/Admin!*"
      ]
    }
  }

  data_flow {
    streams      = ["Microsoft-Event"]
    destinations = ["law"]
  }
}
