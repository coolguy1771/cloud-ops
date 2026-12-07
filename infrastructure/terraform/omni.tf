# Omni cluster lifecycle — managed via the official Sidero Omni Terraform provider.
# https://docs.siderolabs.com/omni/cluster-management/terraform-and-omni
#
# Authenticate with OMNI_SERVICE_ACCOUNT_KEY (base64 service account key from
# `omnictl serviceaccount create`) and set omni_endpoint in terraform.tfvars.

resource "omni_cluster" "this" {
  name               = var.cluster_name
  kubernetes_version = var.kubernetes_version
  talos_version      = var.talos_version
}

resource "omni_machine_set" "control_plane" {
  cluster = omni_cluster.this.name
  role    = "controlplane"
}

# Control-plane system extensions. The control-plane Hetzner image shipped with
# gvisor, kata-containers, wasmedge and stargz-snapshotter; nothing uses those
# runtimes (no RuntimeClasses), and stargz broke cp-2 on 2026-11-24: switching the
# CRI snapshotter overlayfs -> stargz with discard_unpacked_layers left image
# records whose layers could no longer be unpacked, so no sandbox could start.
# Match the workers instead.
resource "omni_machine_extensions" "control_plane" {
  cluster    = omni_cluster.this.name
  extensions = ["siderolabs/qemu-guest-agent"]

  selector = {
    machine_set = omni_machine_set.control_plane.id
  }
}

# The workers machine set is defined in hetzner_infra_provider.tf — it draws
# from a MachineClass (dynamic allocation) rather than being declared here.

resource "omni_machine_set_node" "control_plane" {
  for_each = toset(local.omni_control_plane_machine_ids)

  cluster     = omni_cluster.this.name
  machine_id  = each.value
  machine_set = omni_machine_set.control_plane.id
}

# Install disk — Omni now owns machine.install.disk and rejects config patches
# overriding it (provider v0.1.0-beta.0). Set it per-machine instead. Control
# plane machine IDs are known (var.control_plane_machine_ids); auto-provisioned
# workers get Omni's default disk selection (single-disk Hetzner servers →
# /dev/sda is the natural default).
resource "omni_machine_install_disk" "control_plane" {
  for_each = toset(local.omni_control_plane_machine_ids)

  machine_id = each.value
  disk       = "/dev/sda"
}
