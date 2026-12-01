# Module
[![GitHub tag](https://img.shields.io/github/tag/qbeyond/terraform-azurerm-alz-rbac.svg)](https://registry.terraform.io/modules/qbeyond/alz-rbac/azurerm/latest)  
[![License](https://img.shields.io/github/license/qbeyond/terraform-azurerm-alz-rbac.svg)](https://github.com/qbeyond/terraform-azurerm-alz-rbac/blob/main/LICENSE)

----

This terraform module creates Azure AD groups and role assignments for management groups and subscriptions. It is specifically designed to work in the governance module that is created by the prerequisites oneshot deployment.

The module is designed to create default groups (Owner, Contributor, and Reader) and assignments for the specified subscriptions and management groups. The module automatically generates the name of the group by prefixing it with `SUB_` for subscriptions and `AMG_` for management groups and adds the role as a suffix.

The Contributor and Owner groups created for subscriptions and management groups are automatically enabled for Privileged Identity Management (PIM).

Custom groups can also be configured with full PIM support.  
This includes:

- enabling PIM for custom Azure AD groups  
- defining individual activation rules per group  
- overriding global PIM defaults per group  
- rendering approval stages only when requested  
- supporting mixed setups of assignable and non-assignable groups  

The `custom_assignments` input variable allows you to define custom groups and assignments, including enabling PIM through the new `pim_settings` object.

TODO: there is currently no stage variable so this module will run into errors when you have no AAD premium license.

The `management_groups` input maps management group IDs to objects containing `display_name`. It can be populated from an existing AVM Azure Landing Zone, including custom management groups, without requiring the CAF module.

The basic example discovers the root management group and its descendants, plus accessible, non-disabled subscriptions in that hierarchy. Set `alz_root_management_group_id` to the existing root's ID if it is not `alz`. Deploy the landing zone first: the example reads existing Azure resources and must know the discovered hierarchy when planning. Management groups outside the root, such as a separate `new` group, are not included. Subscription display names must be unique within the selected hierarchy because they are used as map keys and in generated group names. The Terraform identity must be able to read the hierarchy and subscriptions; inaccessible subscriptions will not be listed.

The example also creates a custom Entra security group with the Security Reader role at the ALZ root; that assignment is inherited by descendants. This is an Azure RBAC assignment, so the group does not need to be assignable to Microsoft Entra directory roles. Review the resulting plan and permissions before applying.

## Required Permissions

When Terraform runs as a service principal, the module uses two separate sets
of permissions:

- The `azuread` provider uses **Microsoft Graph** to create and manage
  Microsoft Entra ID groups and configure PIM for Groups policies.
- The `azurerm` provider uses **Azure RBAC** to assign Azure roles to those
  groups at existing management group or subscription scopes.

### Microsoft Graph application permissions

On the app registration used by the `azuread` provider, add the [Graph Permissions](https://registry.terraform.io/providers/hashicorp/azuread/latest/docs/resources/group_role_management_policy)
below as **Application permissions**, not **Delegated permissions**, and grant
admin consent in the target Entra tenant. 

| Permission | When required | Purpose |
| --- | --- | --- |
| `Group.ReadWrite.All` | When Terraform creates and manages Entra ID groups | Allows the provider to manage groups throughout the Terraform lifecycle. This permission is tenant-wide; it is not restricted to the groups created by this module. |
| `RoleManagementPolicy.ReadWrite.AzureADGroup` | When Terraform manages PIM for Groups policies | Allows the provider to manage PIM policy settings, such as activation duration, approval, and MFA requirements. It does not grant permission to create groups or make users eligible for group membership. |
| `RoleManagement.ReadWrite.Directory` | Only when a group is created with `assignable_to_role = true` | Required in addition to the group permission when creating a group that can be assigned a Microsoft Entra directory role. Do not grant it for groups used only for Azure RBAC. |

An Entra group does not need `assignable_to_role = true` to receive Azure
`Owner`, `Contributor`, or `Reader`, or to be governed by PIM for Groups.

See the AzureAD provider documentation for
[`azuread_group`](https://registry.terraform.io/providers/hashicorp/azuread/latest/docs/resources/group)
and
[`azuread_group_role_management_policy`](https://registry.terraform.io/providers/hashicorp/azuread/latest/docs/resources/group_role_management_policy).


### Azure RBAC permissions

Assign **Role Based Access Control Administrator** to the service principal
used by the `azurerm` provider at each target management group or subscription,
or at the lowest common ancestor that covers all target scopes. Terraform needs
to read role definitions and role assignments, create role assignments, and
delete assignments during replacement or destroy.

- If Terraform manages assignments on a management group itself, a grant on
  one of its subscriptions is not sufficient. Grant access on that management
  group or an ancestor.
- Do not grant access at the Tenant Root Management Group unless Terraform
  needs to manage assignments at that scope or across the entire hierarchy.
- If the RBAC administrator assignment has a delegation condition, it must
  allow Terraform to create and delete the configured assignments. For
  example, a condition that allows only `Contributor` and `Reader` will block
  any `Owner` assignments created by the module.

An existing `Owner` or `User Access Administrator` assignment at the relevant
scope can authorize the Azure role assignments, but neither is required if
`Role Based Access Control Administrator` is granted.



<!-- BEGIN_TF_DOCS -->
## Usage

```hcl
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
```

## Requirements

| Name | Version |
|------|---------|
| <a name="requirement_azuread"></a> [azuread](#requirement\_azuread) | >= 3.0.2 |
| <a name="requirement_azurerm"></a> [azurerm](#requirement\_azurerm) | ~> 4.0 |

## Inputs

| Name | Description | Type | Default | Required |
|------|-------------|------|---------|:--------:|
| <a name="input_custom_groups"></a> [custom\_groups](#input\_custom\_groups) | <pre>"<group_name>" = {<br/>  azuread_role_assignable = optional(bool)<br/>  role_assignments = {<br/>    "<role_assignment>" = ["<scope>"]<br/>  }<br/>  pim_settings = optional({...})  (individual PIM settings for this group)<br/>}</pre> | <pre>map(object({<br/>    security_enabled        = optional(bool, true)<br/>    azuread_role_assignable = optional(bool)<br/>    role_assignments        = map(list(string))<br/>    pim_settings            = optional(object({<br/>      max_duration          = optional(string, "PT10H")<br/>      require_justification = optional(bool, true)<br/>      require_approval      = optional(bool, false)<br/>      approver_group_id     = optional(string)<br/>    }))<br/>  }))</pre> | `{}` | no |
| <a name="input_groups_config"></a> [groups\_config](#input\_groups\_config) | Optional config for AAD groups by scope and role | <pre>object({<br/>    subscriptions = optional(object({<br/>      owner = optional(object({<br/>        security_enabled   = optional(bool, true)<br/>        assignable_to_role = optional(bool, false)<br/>      }))<br/>      contributor = optional(object({<br/>        security_enabled   = optional(bool, true)<br/>        assignable_to_role = optional(bool, false)<br/>      }))<br/>      reader = optional(object({<br/>        security_enabled   = optional(bool, true)<br/>        assignable_to_role = optional(bool, false)<br/>      }))<br/>    }))<br/>    management_groups = optional(object({<br/>      owner = optional(object({<br/>        security_enabled   = optional(bool, true)<br/>        assignable_to_role = optional(bool, false)<br/>      }))<br/>      contributor = optional(object({<br/>        security_enabled   = optional(bool, true)<br/>        assignable_to_role = optional(bool, false)<br/>      }))<br/>      reader = optional(object({<br/>        security_enabled   = optional(bool, true)<br/>        assignable_to_role = optional(bool, false)<br/>      }))<br/>    }))<br/>  })</pre> | `{}` | no |
| <a name="input_management_groups"></a> [management\_groups](#input\_management\_groups) | <pre>"<management_group_id>" = {<br/>    display_name = "<management_group_name>"<br/>  }</pre> | <pre>map(object({<br/>    display_name = string<br/>  }))</pre> | `{}` | no |
| <a name="input_pim_settings"></a> [pim\_settings](#input\_pim\_settings) | PIM settings configuration for Owner and Contributor roles | <pre>object({<br/>    owner = optional(object({<br/>      max_duration          = optional(string, "PT10H")<br/>      require_justification = optional(bool, true)<br/>      require_approval      = optional(bool, false)<br/>      approver_group_id     = optional(string)<br/>    }))<br/>    contributor = optional(object({<br/>      max_duration          = optional(string, "PT10H")<br/>      require_justification = optional(bool, true)<br/>      require_approval      = optional(bool, false)<br/>      approver_group_id     = optional(string)<br/>    }))<br/>  })</pre> | `{}` | no |
| <a name="input_subscriptions"></a> [subscriptions](#input\_subscriptions) | Mapping of subscription names to subscription IDs. | `map(string)` | `{}` | no |
## Outputs

| Name | Description |
|------|-------------|
| <a name="output_aad_groups"></a> [aad\_groups](#output\_aad\_groups) | All AAD Groups that have been created. |

      ## Resource types

      | Type | Used |
      |------|-------|
        | [azuread_group](https://registry.terraform.io/providers/hashicorp/azuread/latest/docs/resources/group) | 7 |
        | [azuread_group_role_management_policy](https://registry.terraform.io/providers/hashicorp/azuread/latest/docs/resources/group_role_management_policy) | 3 |
        | [azurerm_role_assignment](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/role_assignment) | 7 |

      **`Used` only includes resource blocks.** `for_each` and `count` meta arguments, as well as resource blocks of modules are not considered.
    
## Modules

No modules.

        ## Resources by Files

            ### main.tf

            | Name | Type |
            |------|------|
                  | [azuread_group.custom_groups](https://registry.terraform.io/providers/hashicorp/azuread/latest/docs/resources/group) | resource |
                  | [azuread_group.management_contributors](https://registry.terraform.io/providers/hashicorp/azuread/latest/docs/resources/group) | resource |
                  | [azuread_group.management_owners](https://registry.terraform.io/providers/hashicorp/azuread/latest/docs/resources/group) | resource |
                  | [azuread_group.management_readers](https://registry.terraform.io/providers/hashicorp/azuread/latest/docs/resources/group) | resource |
                  | [azuread_group.subscription_contributors](https://registry.terraform.io/providers/hashicorp/azuread/latest/docs/resources/group) | resource |
                  | [azuread_group.subscription_owners](https://registry.terraform.io/providers/hashicorp/azuread/latest/docs/resources/group) | resource |
                  | [azuread_group.subscription_readers](https://registry.terraform.io/providers/hashicorp/azuread/latest/docs/resources/group) | resource |
                  | [azuread_group_role_management_policy.pim_contributor](https://registry.terraform.io/providers/hashicorp/azuread/latest/docs/resources/group_role_management_policy) | resource |
                  | [azuread_group_role_management_policy.pim_custom_groups](https://registry.terraform.io/providers/hashicorp/azuread/latest/docs/resources/group_role_management_policy) | resource |
                  | [azuread_group_role_management_policy.pim_owner](https://registry.terraform.io/providers/hashicorp/azuread/latest/docs/resources/group_role_management_policy) | resource |
                  | [azurerm_role_assignment.custom_groups](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/role_assignment) | resource |
                  | [azurerm_role_assignment.management_contributors](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/role_assignment) | resource |
                  | [azurerm_role_assignment.management_owners](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/role_assignment) | resource |
                  | [azurerm_role_assignment.management_readers](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/role_assignment) | resource |
                  | [azurerm_role_assignment.subscription_contributors](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/role_assignment) | resource |
                  | [azurerm_role_assignment.subscription_owners](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/role_assignment) | resource |
                  | [azurerm_role_assignment.subscription_readers](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/resources/role_assignment) | resource |
                  | [azurerm_client_config.current](https://registry.terraform.io/providers/hashicorp/azurerm/latest/docs/data-sources/client_config) | data source |
    
<!-- END_TF_DOCS -->

## Contribute 

Please use Pull requests to contribute.

When a new Feature or Fix is ready to be released, create a new Github release and adhere to [Semantic Versioning 2.0.0](https://semver.org/lang/de/spec/v2.0.0.html).