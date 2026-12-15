terraform {
  required_version = ">= 1.9.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.20"
    }
    azuread = {
      source  = "hashicorp/azuread"
      version = "~> 3.0"
    }
    azapi = {
      source  = "azure/azapi"
      version = "~> 2.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }

  # Placeholder: point this at the team's existing Terraform state storage.
  # backend "azurerm" {
  #   resource_group_name  = "<STATE_RG>"
  #   storage_account_name = "<STATE_STORAGE_ACCOUNT>"
  #   container_name       = "tfstate"
  #   key                  = "fslogix-admin-portal.tfstate"
  #   use_azuread_auth     = true
  # }
}

provider "azurerm" {
  subscription_id     = var.subscription_id
  storage_use_azuread = true
  features {
    key_vault {
      purge_soft_delete_on_destroy = false
    }
  }
}

provider "azuread" {}

provider "azapi" {}
