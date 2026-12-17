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
  retention_in_days   = 30 # workspace default; the tables below are set to var.history_days
  tags                = var.tags
}

# ---------------------------------------------------------------------------
# Log Analytics holds only what the VDAs send. Everything else is in Azure SQL.
# Use a dedicated workspace: the retention below also applies to the Event table.
# ---------------------------------------------------------------------------
locals {
  agent_tables = {
    FSLx_AgentHeartbeat = {
      file = "hb-*.json"
      columns = {
        TimeGenerated = "datetime", RunId = "string", Seq = "long", HostFqdn = "string", HostIps = "string", BootTime = "datetime"
        AgentVersion  = "string", ImageVersion = "string", FslogixVersion = "string", SessionCount = "int", ContainerCount = "int"
        RunDurationMs = "long", Errors = "string"
      }
    }
    FSLx_AgentContainer = {
      file = "ctr-*.json"
      columns = {
        TimeGenerated   = "datetime", RunId = "string", ContainerType = "string", VhdPath = "string", StorageAccount = "string"
        Share           = "string", RelPath = "string", UserSid = "string", UserName = "string", WinSessionId = "int"
        SessionState    = "string", LogonTime = "datetime", AttachTime = "datetime", DiskNumber = "int", IsReadOnly = "boolean"
        VolumeSizeBytes = "long", VolumeFreeBytes = "long", FslxStatus = "string", FslxError = "string", Source = "string"
        LoadProfileMs   = "real"
      }
    }
  }
  # Added by the Azure Monitor Agent itself
  ama_columns = { Computer = "string", FilePath = "string" }
}

resource "azapi_resource" "agent_table" {
  for_each  = local.agent_tables
  type      = "Microsoft.OperationalInsights/workspaces/tables@2022-10-01"
  name      = "${each.key}_CL"
  parent_id = azurerm_log_analytics_workspace.this.id

  body = {
    properties = {
      plan                 = "Analytics"
      retentionInDays      = var.history_days
      totalRetentionInDays = var.history_days
      schema = {
        name    = "${each.key}_CL"
        columns = [for n, t in merge(each.value.columns, local.ama_columns) : { name = n, type = t }]
      }
    }
  }
}

# The FSLogix event logs go to the built-in Event table
resource "azapi_update_resource" "event_retention" {
  type      = "Microsoft.OperationalInsights/workspaces/tables@2022-10-01"
  name      = "Event"
  parent_id = azurerm_log_analytics_workspace.this.id
  body = {
    properties = {
      retentionInDays      = var.history_days
      totalRetentionInDays = var.history_days
    }
  }
}

# ---------------------------------------------------------------------------
# Agent files from the VDAs (Azure Monitor Agent, custom JSON logs)
# ---------------------------------------------------------------------------
resource "azurerm_monitor_data_collection_endpoint" "agent" {
  name                          = "dce-${var.name_prefix}"
  resource_group_name           = azurerm_resource_group.this.name
  location                      = azurerm_resource_group.this.location
  public_network_access_enabled = true # the agent signs in with the VM identity; switch to AMPLS later if required
  tags                          = var.tags
}

resource "azapi_resource" "agent_dcr" {
  type      = "Microsoft.Insights/dataCollectionRules@2023-03-11"
  name      = "dcr-${var.name_prefix}-agent"
  parent_id = azurerm_resource_group.this.id
  location  = azurerm_resource_group.this.location
  tags      = var.tags

  body = {
    kind = "Windows"
    properties = {
      dataCollectionEndpointId = azurerm_monitor_data_collection_endpoint.agent.id
      streamDeclarations = {
        for k, t in local.agent_tables : "Custom-${k}" => {
          columns = [for n, ty in merge(t.columns, local.ama_columns) : { name = n, type = ty }]
        }
      }
      dataSources = {
        logFiles = [for k, t in local.agent_tables : {
          name         = k
          streams      = ["Custom-${k}"]
          format       = "json"
          filePatterns = ["C:\\ProgramData\\FslxAgent\\logs\\${t.file}"]
        }]
      }
      destinations = { logAnalytics = [{ name = "law", workspaceResourceId = azurerm_log_analytics_workspace.this.id }] }
      dataFlows = [for k, t in local.agent_tables : {
        streams      = ["Custom-${k}"]
        destinations = ["law"]
        transformKql = "source"
        outputStream = "Custom-${k}_CL"
      }]
    }
  }

  response_export_values = ["id"]
  depends_on             = [azapi_resource.agent_table]
}

# ---------------------------------------------------------------------------
# FSLogix event logs from the VDAs (Azure Monitor Agent)
# Associate both DCRs with the Citrix machine catalogs via Azure Policy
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
