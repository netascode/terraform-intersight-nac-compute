locals {
  server_reservation_reference_types = {
    ip   = "ippool.ReservationReference"
    mac  = "macpool.ReservationReference"
    uuid = "uuidpool.ReservationReference"
    wwnn = "fcpool.ReservationReference"
    wwpn = "fcpool.ReservationReference"
  }

  server_reservation_inputs = {
    for s in local.intersight_servers : s.key => [
      for r in s.reservations[*] : {
        identity        = r.identity
        identity_type   = r.identity_type
        pool_key        = strcontains(r.pool_name, "/") ? r.pool_name : "${s.org_name}/${r.pool_name}"
        ip_type         = try(r.ip_type, null)
        management_type = lower(coalesce(try(r.management_type, null), "iscsi"))
        interface       = try(coalesce(r.interface, ""), "")
      }
    ] if var.manage_servers
  }

  # The key identifies a reservation independently of the server or interface using it.
  server_reservations_by_profile = {
    for name, reservations in local.server_reservation_inputs : name => {
      for r in reservations : "${r.identity_type}/${r.pool_key}/${lower(r.identity)}" => r
    }
  }
  server_reservations = {
    for item in flatten([
      for reservations in values(local.server_reservations_by_profile) : [
        for key, r in reservations : { key = key, reservation = r }
      ]
    ]) : item.key => item.reservation
  }

  server_reservation_managed_pool_moids = {
    ip   = { for k, r in intersight_ippool_pool.ip_pool : k => r.moid }
    mac  = { for k, r in intersight_macpool_pool.mac_pool : k => r.moid }
    uuid = { for k, r in intersight_uuidpool_pool.uuid_pool : k => r.moid }
    wwnn = { for k, r in intersight_fcpool_pool.wwnn_pool : k => r.moid }
    wwpn = { for k, r in intersight_fcpool_pool.wwpn_pool : k => r.moid }
  }

  server_reservation_remote_pool_keys = {
    for kind in keys(local.server_reservation_managed_pool_moids) : kind => var.manage_servers ? setsubtract(
      toset([for r in values(local.server_reservations) : r.pool_key if r.identity_type == kind]),
      toset(keys(local.server_reservation_managed_pool_moids[kind])),
    ) : toset([])
  }

  server_reservation_remote_pools = {
    ip   = data.intersight_ippool_pool.server_reservation
    mac  = data.intersight_macpool_pool.server_reservation
    uuid = data.intersight_uuidpool_pool.server_reservation
    wwnn = data.intersight_fcpool_pool.server_reservation_wwnn
    wwpn = data.intersight_fcpool_pool.server_reservation_wwpn
  }
  server_reservation_pool_moids = {
    for kind, managed in local.server_reservation_managed_pool_moids : kind => merge(managed, {
      for key, d in local.server_reservation_remote_pools[kind] : key => [
        for r in d.results : r.moid
        if try(r.organization[0].moid, "") == local.org_moids[split("/", key)[0]]
        && (!contains(["wwnn", "wwpn"], kind) || try(r.pool_purpose, "") == upper(kind))
      ][0]
    })
  }

  server_reservation_moids = merge(
    { for k, r in intersight_ippool_reservation.server : k => r.moid },
    { for k, r in intersight_macpool_reservation.server : k => r.moid },
    { for k, r in intersight_uuidpool_reservation.server : k => r.moid },
    { for k, r in intersight_fcpool_reservation.server : k => r.moid },
  )
}

data "intersight_ippool_pool" "server_reservation" {
  for_each = local.server_reservation_remote_pool_keys.ip
  name     = split("/", each.key)[1]
}

data "intersight_macpool_pool" "server_reservation" {
  for_each = local.server_reservation_remote_pool_keys.mac
  name     = split("/", each.key)[1]
}

data "intersight_uuidpool_pool" "server_reservation" {
  for_each = local.server_reservation_remote_pool_keys.uuid
  name     = split("/", each.key)[1]
}

data "intersight_fcpool_pool" "server_reservation_wwnn" {
  for_each     = local.server_reservation_remote_pool_keys.wwnn
  name         = split("/", each.key)[1]
  pool_purpose = "WWNN"
}

data "intersight_fcpool_pool" "server_reservation_wwpn" {
  for_each     = local.server_reservation_remote_pool_keys.wwpn
  name         = split("/", each.key)[1]
  pool_purpose = "WWPN"
}

resource "intersight_ippool_reservation" "server" {
  for_each = { for k, r in local.server_reservations : k => r if r.identity_type == "ip" }

  allocation_type = "dynamic"
  identity        = each.value.identity
  ip_type         = each.value.ip_type

  organization {
    object_type = "organization.Organization"
    moid        = local.org_moids[split("/", each.value.pool_key)[0]]
  }
  pool {
    object_type = "ippool.Pool"
    moid        = local.server_reservation_pool_moids.ip[each.value.pool_key]
  }
}

resource "intersight_macpool_reservation" "server" {
  for_each = { for k, r in local.server_reservations : k => r if r.identity_type == "mac" }

  allocation_type = "dynamic"
  identity        = each.value.identity

  organization {
    object_type = "organization.Organization"
    moid        = local.org_moids[split("/", each.value.pool_key)[0]]
  }
  pool {
    object_type = "macpool.Pool"
    moid        = local.server_reservation_pool_moids.mac[each.value.pool_key]
  }
}

resource "intersight_uuidpool_reservation" "server" {
  for_each = { for k, r in local.server_reservations : k => r if r.identity_type == "uuid" }

  allocation_type = "dynamic"
  identity        = each.value.identity

  organization {
    object_type = "organization.Organization"
    moid        = local.org_moids[split("/", each.value.pool_key)[0]]
  }
  pool {
    object_type = "uuidpool.Pool"
    moid        = local.server_reservation_pool_moids.uuid[each.value.pool_key]
  }
}

resource "intersight_fcpool_reservation" "server" {
  for_each = { for k, r in local.server_reservations : k => r if contains(["wwnn", "wwpn"], r.identity_type) }

  allocation_type = "dynamic"
  identity        = each.value.identity
  id_purpose      = upper(each.value.identity_type)

  organization {
    object_type = "organization.Organization"
    moid        = local.org_moids[split("/", each.value.pool_key)[0]]
  }
  pool {
    object_type = "fcpool.Pool"
    moid        = local.server_reservation_pool_moids[each.value.identity_type][each.value.pool_key]
  }
}
