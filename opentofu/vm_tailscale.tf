# ##############################################################################
# vm_tailscale.tf
# Deploying Tailscale node to act as a subnet router (192.168.1.0/24).
# ##############################################################################

resource "proxmox_virtual_environment_vm" "tailscale" {
  name        = "tailscale"
  description = "Tailscale Subnet Router — ${var.tailscale_ip}"
  node_name   = var.proxmox_node
  vm_id       = var.vmid_base + 5
  on_boot     = true
  started     = true

  clone {
    vm_id = var.rocky_template_vmid
    full  = true
  }

  cpu {
    cores = 2
    type  = "host"
  }

  memory {
    dedicated = 1024
  }

  network_device {
    bridge = var.network_bridge_lan
    model  = "virtio"
  }

  disk {
    datastore_id = var.storage_pool
    interface    = "scsi0"
    size         = 10
    discard      = "on"
    iothread     = true
  }

  initialization {
    ip_config {
      ipv4 {
        address = "${var.tailscale_ip}/24"
        gateway = var.network_gateway
      }
    }
    # dns {
    #   servers = var.dns_servers
    # }
    user_data_file_id = proxmox_virtual_environment_file.tailscale_userdata.id
  }

  operating_system { type = "l26" }
  agent            { enabled = true }
}

resource "proxmox_virtual_environment_file" "tailscale_userdata" {
  content_type = "snippets"
  datastore_id = "local"
  node_name    = var.proxmox_node

  source_raw {
    file_name = "tailscale-userdata.yaml"
    data      = <<-EOT
      #cloud-config
      hostname: tailscale-router
      chpasswd:
        list: |
          ${var.tailscale_username}:${var.tailscale_password}
        expire: False
      users:
        - default
        - name: ${var.tailscale_username}
          groups:
            - sudo
          ssh_authorized_keys:
            - ${var.ssh_public_key}
          sudo: ['ALL=(ALL) NOPASSWD:ALL']
          shell: /bin/bash
      package_update: true
      package_upgrade: true
      packages:
        - curl
        - wget
        - qemu-guest-agent

      runcmd:
        - systemctl enable qemu-guest-agent
        - systemctl start qemu-guest-agent

        # Enable IP forwarding for Tailscale subnet routing
        - |
          cat >> /etc/sysctl.d/99-tailscale.conf <<EOF
          net.ipv4.ip_forward = 1
          net.ipv6.conf.all.forwarding = 1
          EOF
        - sysctl -p /etc/sysctl.d/99-tailscale.conf

        # Add Tailscale repository and install Tailscale
        - curl -fsSL https://tailscale.com/install.sh | sh

        - nmcli connection modify "cloud-init eth0" +ipv4.addresses 192.168.58.1/24
        - nmcli connection up "cloud-init eth0"

        - firewall-cmd --permanent --zone=trusted --add-source=192.168.58.0/24
        - firewall-cmd --reload

        # Enable Tailscale service (manual login required afterwards)
        - systemctl enable --now tailscaled
    EOT
  }
}

# resource "proxmox_backup_job" "weekly_vm_backup" {
#   node_name  = var.proxmox_node
#   enabled    = true
#   schedule   = "sun 02:00" # Runs every Sunday at 2:00 AM
#   storage_id = var.storage_pool
#   mode       = "snapshot"
#   selection {
#     vms = [
#       proxmox_virtual_environment_vm.jenkins.vm_id,
#       proxmox_virtual_environment_vm.tailscale.vm_id
#     ]
#   }
#   retention {
#     keep_daily   = 7
#     keep_weekly  = 4
#     keep_monthly = 12
#   }
# }