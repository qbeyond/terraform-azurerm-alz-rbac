terraform {
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
    azuread = {
      source  = "hashicorp/azuread"
      version = ">= 3.0.2"
    }
  }
}

provider "azurerm" {
  features {}
}

variable "alz_root_management_group_id" {
  description = "ID of the existing AVM Azure Landing Zone root management group."
  type        = string
  default     = "alz"
}

data "azurerm_subscriptions" "available" {}

data "azurerm_management_group" "root" {
  name = var.alz_root_management_group_id
}

data "azurerm_management_group" "descendants" {
  for_each = toset(data.azurerm_management_group.root.all_management_group_ids)

  name = basename(each.value)
}

locals {
  alz_subscription_ids = toset([
    for id in data.azurerm_management_group.root.all_subscription_ids : basename(id)
  ])

  subscriptions = {
    for subscription in data.azurerm_subscriptions.available.subscriptions :
    subscription.display_name => subscription.subscription_id
    if subscription.state != "Disabled"
    && subscription.state != "Deleted"
    && contains(local.alz_subscription_ids, subscription.subscription_id)
  }

  management_groups = merge(
    {
      (data.azurerm_management_group.root.name) = {
        display_name = data.azurerm_management_group.root.display_name
      }
    },
    {
      for id, group in data.azurerm_management_group.descendants :
      basename(id) => { display_name = group.display_name }
    }
  )
}

module "alz_rbac" {
  source = "../../"

  subscriptions     = local.subscriptions
  management_groups = local.management_groups

  custom_groups = {
    "AMG_ALZ_SECURITY_READER" = {
      azuread_role_assignable = false
      role_assignments = {
        "Security Reader" = ["mg:${data.azurerm_management_group.root.name}"]
      }
    }
  }
}
