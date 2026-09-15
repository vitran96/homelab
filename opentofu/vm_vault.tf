resource "proxmox_virtual_environment_vm" "vault" {
  name        = "vault"
  description = "Vault server - ${var.vault_ip}"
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
    dedicated = 2048
  }

  network_device {
    bridge = var.network_bridge_lan
    model  = "virtio"
  }

  disk {
    datastore_id = var.storage_pool
    interface    = "scsi0"
    size         = 60
    discard      = "on"
    iothread     = true
  }

  initialization {
    ip_config {
      ipv4 {
        address = "${var.vault_ip}/24"
        gateway = var.network_gateway
      }
    }
    dns {
      servers = var.dns_servers
    }
    user_data_file_id = proxmox_virtual_environment_file.vault_userdata.id
  }

  serial_device {}
  operating_system { type = "l26" }
  agent            { enabled = true }
}

resource "proxmox_virtual_environment_file" "vault_userdata" {
  content_type = "snippets"
  datastore_id = "local"
  node_name    = var.proxmox_node

  source_raw {
    file_name = "vault-userdata.yaml"
    data      = <<-EOT
      #cloud-config
      hostname: vault-server
      chpasswd:
        list: |
          ${var.vault_username}:${var.vault_password}
        expire: False
      users:
        - default
        - name: ${var.vault_username}
          groups:
            - wheel
          ssh_authorized_keys:
            - ${var.ssh_public_key}
          sudo: ['ALL=(ALL) NOPASSWD:ALL']
          shell: /bin/bash
      package_update: true
      package_upgrade: true
      packages:
        - curl
        - git
        - sqlite
        - qemu-guest-agent
        - unzip

      runcmd:
        - systemctl enable --now qemu-guest-agent
        - mkdir -p /opt/vault/data /etc/vault.d
        - chown -R ${var.vault_username}:${var.vault_username} /opt/vault
        - curl -fsSL https://releases.hashicorp.com/vault/2.1.0/vault_2.1.0_linux_amd64.zip -o /tmp/vault.zip
        - unzip -o /tmp/vault.zip -d /usr/local/bin/
        - chmod a+x /usr/local/bin/vault
        - rm -f /tmp/vault.zip
        - |
          cat > /etc/systemd/system/vault.service <<SERVICE
          [Unit]
          Description="HashiCorp Vault - A tool for managing secrets"
          Documentation=https://developer.hashicorp.com/vault/docs
          Requires=network-online.target
          After=network-online.target
          ConditionFileNotEmpty=/etc/vault.d/vault.hcl
          StartLimitIntervalSec=60
          StartLimitBurst=3

          [Service]
          Type=simple
          User=${var.vault_username}
          Group=${var.vault_username}
          ProtectSystem=full
          ProtectHome=read-only
          PrivateTmp=yes
          PrivateDevices=yes
          SecureBits=keep-caps
          AmbientCapabilities=CAP_IPC_LOCK
          CapabilityBoundingSet=CAP_SYSLOG CAP_IPC_LOCK
          NoNewPrivileges=yes
          ExecStart=/usr/local/bin/vault server -config=/etc/vault.d/vault.hcl
          ExecReload=/bin/kill --signal HUP $MAINPID
          KillMode=process
          KillSignal=SIGINT
          Restart=on-failure
          RestartSec=5
          TimeoutStopSec=30
          LimitNOFILE=65536
          LimitMEMLOCK=infinity
          LimitCORE=0

          [Install]
          WantedBy=multi-user.target
          SERVICE
        - |
          cat > /etc/vault.d/vault.hcl <<EOF
          ui = true
          disable_mlock = true

          storage "file" {
            path = "/opt/vault/data"
          }

          listener "tcp" {
            address     = "0.0.0.0:8200"
            tls_disable = 1
          }
          EOF
        - chown -R ${var.vault_username}:${var.vault_username} /etc/vault.d
        - chmod 640 /etc/vault.d/vault.hcl
        - restorecon -v /usr/local/bin/vault || true
        - systemctl daemon-reload
        - systemctl enable --now vault
        - echo "==> Vault ready at http://${var.vault_ip}:8200"
    EOT
  }
}