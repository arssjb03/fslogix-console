# ---------------------------------------------------------------------------
# Entra app registration for the portal (Easy Auth) with app roles
# ---------------------------------------------------------------------------
resource "random_uuid" "role_reader" {}
resource "random_uuid" "role_operator" {}
resource "random_uuid" "role_approver" {}

locals {
  webapp_name = "app-${var.name_prefix}-${random_string.suffix.result}"
}

resource "azuread_application" "portal" {
  display_name     = "FSLogix Console"
  sign_in_audience = "AzureADMyOrg"
  owners           = [data.azurerm_client_config.current.object_id]

  app_role {
    id                   = random_uuid.role_reader.result
    allowed_member_types = ["User"]
    display_name         = "Portal Reader"
    description          = "Read-only access to the FSLogix Console."
    value                = "Portal.Reader"
    enabled              = true
  }

  # Releases 2 and 3 - defined now so the roles exist, but they grant nothing yet.
  app_role {
    id                   = random_uuid.role_operator.result
    allowed_member_types = ["User"]
    display_name         = "Portal Operator"
    description          = "Release 2: can ask for actions (close handle, reset, restore)."
    value                = "Portal.Operator"
    enabled              = true
  }

  app_role {
    id                   = random_uuid.role_approver.result
    allowed_member_types = ["User"]
    display_name         = "Portal Approver"
    description          = "Release 3: approves archive requests made by someone else."
    value                = "Portal.Approver"
    enabled              = true
  }

  web {
    redirect_uris = ["https://${local.webapp_name}.azurewebsites.net/.auth/login/aad/callback"]
    implicit_grant {
      id_token_issuance_enabled = true
    }
  }

  required_resource_access {
    resource_app_id = "00000003-0000-0000-c000-000000000000" # Microsoft Graph
    resource_access {
      id   = "e1fe6dd8-ba31-4d61-89e7-88639da4683d" # User.Read (delegated)
      type = "Scope"
    }
  }
}

resource "azuread_service_principal" "portal" {
  client_id                    = azuread_application.portal.client_id
  app_role_assignment_required = true # only assigned users/groups can sign in
  owners                       = [data.azurerm_client_config.current.object_id]
}

resource "azuread_app_role_assignment" "readers" {
  app_role_id         = random_uuid.role_reader.result
  principal_object_id = var.portal_reader_group_object_id
  resource_object_id  = azuread_service_principal.portal.object_id
}

# Sign-in without a client secret: the app registration trusts this identity instead.
# It is used for nothing else and has no role anywhere.
resource "azurerm_user_assigned_identity" "signin" {
  name                = "id-${var.name_prefix}-signin"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  tags                = var.tags
}

resource "azuread_application_federated_identity_credential" "signin" {
  application_id = azuread_application.portal.id
  display_name   = "console-signin"
  description    = "The web app proves its identity with a managed identity"
  issuer         = "https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/v2.0"
  subject        = azurerm_user_assigned_identity.signin.principal_id
  audiences      = ["api://AzureADTokenExchange"]
}

# ---------------------------------------------------------------------------
# App Service (Linux, .NET 10) — internal only, Entra sign-in enforced
# ---------------------------------------------------------------------------
resource "azurerm_service_plan" "web" {
  name                = "asp-${var.name_prefix}-web"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  os_type             = "Linux"
  sku_name            = "P0v3"
  tags                = var.tags
}

resource "azurerm_linux_web_app" "portal" {
  name                          = local.webapp_name
  resource_group_name           = azurerm_resource_group.this.name
  location                      = azurerm_resource_group.this.location
  service_plan_id               = azurerm_service_plan.web.id
  https_only                    = true
  public_network_access_enabled = false # reachable only through the private endpoint
  client_affinity_enabled       = true  # Blazor Server circuits are sticky
  virtual_network_subnet_id     = var.webapp_integration_subnet_id
  tags                          = var.tags

  identity {
    type         = "SystemAssigned, UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.signin.id]
  }

  site_config {
    always_on                         = true
    ftps_state                        = "Disabled"
    minimum_tls_version               = "1.2"
    http2_enabled                     = true
    vnet_route_all_enabled            = true
    health_check_path                 = "/healthz"
    health_check_eviction_time_in_min = 5

    application_stack {
      dotnet_version = "10.0"
    }
  }

  app_settings = {
    LogAnalytics__WorkspaceId              = azurerm_log_analytics_workspace.this.workspace_id
    Sql__Server                            = azurerm_mssql_server.this.fully_qualified_domain_name
    Sql__Database                          = azurerm_mssql_database.this.name
    OVERRIDE_USE_MI_FIC_ASSERTION_CLIENTID = azurerm_user_assigned_identity.signin.client_id
    WEBSITE_RUN_FROM_PACKAGE               = "1"
  }

  sticky_settings {
    app_setting_names = ["OVERRIDE_USE_MI_FIC_ASSERTION_CLIENTID"]
  }

  auth_settings_v2 {
    auth_enabled           = true
    require_authentication = true
    unauthenticated_action = "RedirectToLoginPage"
    default_provider       = "azureactivedirectory"
    excluded_paths         = ["/healthz"]

    active_directory_v2 {
      client_id                  = azuread_application.portal.client_id
      tenant_auth_endpoint       = "https://login.microsoftonline.com/${data.azurerm_client_config.current.tenant_id}/v2.0"
      client_secret_setting_name = "OVERRIDE_USE_MI_FIC_ASSERTION_CLIENTID" # not a secret: the ID of the sign-in identity
      allowed_audiences          = [azuread_application.portal.client_id, "api://${azuread_application.portal.client_id}"]
    }

    login {
      token_store_enabled = true
    }
  }

  logs {
    http_logs {
      file_system {
        retention_in_days = 7
        retention_in_mb   = 35
      }
    }
  }
}

resource "azurerm_private_endpoint" "portal" {
  name                = "pe-${local.webapp_name}"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  subnet_id           = var.private_endpoint_subnet_id
  tags                = var.tags

  private_service_connection {
    name                           = "psc-${local.webapp_name}"
    private_connection_resource_id = azurerm_linux_web_app.portal.id
    subresource_names              = ["sites"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "default"
    private_dns_zone_ids = [var.privatelink_websites_dns_zone_id]
  }
}

resource "azurerm_monitor_diagnostic_setting" "portal" {
  name                       = "diag-to-law"
  target_resource_id         = azurerm_linux_web_app.portal.id
  log_analytics_workspace_id = azurerm_log_analytics_workspace.this.id

  enabled_log {
    category = "AppServiceHTTPLogs"
  }
  enabled_log {
    category = "AppServiceAuditLogs"
  }
  enabled_log {
    category = "AppServiceAppLogs"
  }
}
