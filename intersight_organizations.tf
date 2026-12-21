locals {
  organizations_managed = [
    for org in try(local.intersight.organizations, []) : {
      name            = org.name
      description     = try(org.description, local.defaults.compute.intersight.organizations.description, "")
      tags            = try(org.tags, [])
      resource_groups = try(org.resource_groups, [])
    } if try(org.managed, local.defaults.compute.intersight.organizations.managed, true)
  ]

  organizations_unmanaged = [
    for org in try(local.intersight.organizations, []) : {
      name = org.name
    } if !try(org.managed, local.defaults.compute.intersight.organizations.managed, true)
  ]
}

locals {
  organization_resource_groups = {
    for group in flatten([
      for org in local.organizations_managed : org.resource_groups
      ]) : group.name => merge(group, {
      target_registration_moids = try(group.target_registration_moids, {})
    }) if var.manage_intersight_organizations
  }
  organization_resource_group_targets = toset(flatten([
    for group in values(local.organization_resource_groups) : group.targets
  ]))
  organization_resource_group_target_results = {
    for name, target in data.intersight_asset_target.organization_resource_group_target : name => target.results
  }
  organization_resource_group_target_matches = {
    for group_name, group in local.organization_resource_groups : group_name => {
      for name in toset(group.targets) : name => flatten([
        for asset in local.organization_resource_group_target_results[name] : [
          for device in asset.registered_device : device.moid
          if device.moid != null && device.moid != "" && (
            contains(keys(group.target_registration_moids), name)
            ? device.moid == group.target_registration_moids[name]
            : length(asset.registered_device) == 1
          )
        ] if contains(keys(group.target_registration_moids), name) || length(local.organization_resource_group_target_results[name]) == 1
      ])
    }
  }
}

data "intersight_asset_target" "organization_resource_group_target" {
  for_each = local.organization_resource_group_targets
  name     = each.key
}

resource "intersight_resource_group" "organization_resource_group" {
  for_each = local.organization_resource_groups

  name        = each.key
  description = try(each.value.description, "${each.key} Resource Group.")
  qualifier   = "Allow-Selectors"

  selectors {
    class_id    = "resource.Selector"
    object_type = "resource.Selector"
    selector = alltrue([
      for matches in values(local.organization_resource_group_target_matches[each.key]) : length(matches) == 1
      ]) ? format("/api/v1/asset/DeviceRegistrations?$filter=%sMoid in ('%s')%s",
      length(each.value.targets) > 1 ? "(" : "",
      join("', '", sort([for matches in values(local.organization_resource_group_target_matches[each.key]) : one(matches)])),
      length(each.value.targets) > 1 ? ")" : "",
    ) : null
  }

  dynamic "tags" {
    for_each = try(each.value.tags, [])
    content {
      key   = tags.value.key
      value = try(tags.value.value, null)
    }
  }

  lifecycle {
    precondition {
      condition     = length(each.value.targets) > 0 && length(each.value.targets) == length(toset(each.value.targets))
      error_message = "Resource group ${each.key} must specify at least one target and cannot repeat a target."
    }

    precondition {
      condition = alltrue([
        for name, moid in each.value.target_registration_moids :
        contains(each.value.targets, name) && can(regex("^[0-9a-f]{24}$", moid))
      ])
      error_message = "Resource group ${each.key} target_registration_moids must map names in targets to 24-character lowercase hexadecimal device registration Moids."
    }

    precondition {
      condition = alltrue([
        for matches in values(local.organization_resource_group_target_matches[each.key]) : length(matches) == 1
      ])
      error_message = "Resource group ${each.key} targets must resolve to exactly one asset with one registered device, or match the configured registration Moid exactly once. Check: ${join(", ", [for name, matches in local.organization_resource_group_target_matches[each.key] : name if length(matches) != 1])}."
    }
  }
}

resource "intersight_organization_organization" "organizations" {
  for_each = { for o in local.organizations_managed : o.name => o if var.manage_intersight_organizations }

  name        = each.value.name
  description = each.value.description

  dynamic "resource_groups" {
    for_each = { for group in each.value.resource_groups : group.name => group }
    content {
      moid        = intersight_resource_group.organization_resource_group[resource_groups.key].moid
      object_type = "resource.Group"
    }
  }

  dynamic "tags" {
    for_each = [for t in try(each.value.tags, []) : t if try(t.type, "KeyValue") != "PathTag"]
    content {
      key   = tags.value.key
      value = try(tags.value.value, "")
    }
  }

  dynamic "tags" {
    for_each = [for t in try(each.value.tags, []) : t if try(t.type, "KeyValue") == "PathTag"]
    content {
      key = tags.value.key
    }
  }
}

data "intersight_organization_organization" "organizations" {
  for_each = merge(
    { for o in local.organizations_unmanaged : o.name => o },
    var.manage_intersight_organizations ? {} : { for o in local.organizations_managed : o.name => o }
  )

  name = each.value.name
}

