resource "proxmox_virtual_environment_vm" "k3s_master" {
  name        = "k3s-master"
  description = "k3s master node — ${var.k3s_master_ip}"
  node_name   = var.proxmox_node
  vm_id       = var.vmid_base + 2   # 202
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
    dedicated = 3584
  }

  network_device {
    bridge = var.network_bridge_lan
    model  = "virtio"
  }

  disk {
    datastore_id = var.storage_pool
    interface    = "scsi0"
    size         = 80
    discard      = "on"
    iothread     = true
  }

  initialization {
    ip_config {
      ipv4 {
        address = "${var.k3s_master_ip}/24"
        gateway = var.network_gateway
      }
    }
    dns {
      servers = var.dns_servers
    }
    user_data_file_id = proxmox_virtual_environment_file.k3s_master_userdata.id
  }

  operating_system { type = "l26" }
  agent            { enabled = true }
}

resource "proxmox_virtual_environment_file" "k3s_master_userdata" {
  content_type = "snippets"
  datastore_id = "local"
  node_name    = var.proxmox_node

  source_raw {
    file_name = "k3s-master-userdata.yaml"
    data      = <<-EOT
      #cloud-config
      # Rocky Linux 10. Two-stage boot:
      #   Boot 1 (cloud-init): packages + kernel modules + upgrade, then reboot.
      #   Boot 2 (k3s-firstboot.service): install k3s on the new kernel, which now has its modules.
      # Progress of stage 2: sudo tail -f /var/log/k3s-firstboot.log

      preserve_hostname: false
      hostname: k3s-master
      fqdn: k3s-master

      users:
        - default
        - name: ${var.k3s_master_username}
          groups: [wheel]
          shell: /bin/bash
          sudo: ['ALL=(ALL) NOPASSWD:ALL']
          lock_passwd: false
          ssh_authorized_keys:
            - ${var.ssh_public_key}

      chpasswd:
        expire: false
        users:
          - name: ${var.k3s_master_username}
            password: ${var.k3s_master_password}
            type: text

      package_update: true
      package_upgrade: true
      packages:
        - curl
        - kernel-modules          # netfilter extensions (xt_comment, xt_conntrack...) needed by kube-proxy/flannel
        - kernel-modules-extra
        - iscsi-initiator-utils   # for Longhorn later
        - nfs-utils
        - qemu-guest-agent

      write_files:
        # Load bridge/overlay modules on every boot
        - path: /etc/modules-load.d/k3s.conf
          permissions: '0644'
          content: |
            br_netfilter
            overlay

        # Disable IPv6: pfSense is IPv4-only, and IPv6 router adverts from the ISP
        # router would otherwise add a second DNS server and a route that bypasses pfSense.
        - path: /etc/sysctl.d/99-disable-ipv6.conf
          permissions: '0644'
          content: |
            net.ipv6.conf.all.disable_ipv6 = 1
            net.ipv6.conf.default.disable_ipv6 = 1
            net.ipv6.conf.lo.disable_ipv6 = 0

        # Same for NetworkManager, so it doesn't re-enable IPv6 or add fe80::1 as DNS
        - path: /etc/NetworkManager/conf.d/90-disable-ipv6.conf
          permissions: '0644'
          content: |
            [connection]
            ipv6.method=disabled

        # Local registry mirror (read by k3s on first start)
        - path: /etc/rancher/k3s/registries.yaml
          permissions: '0644'
          content: |
            mirrors:
              "${var.registry_ip}:5000":
                endpoint:
                  - "http://${var.registry_ip}:5000"

        # Stage 2: k3s install script
        - path: /usr/local/sbin/k3s-firstboot.sh
          permissions: '0755'
          content: |
            #!/usr/bin/env bash
            set -euo pipefail
            exec >>/var/log/k3s-firstboot.log 2>&1
            echo "=== k3s first boot: $(date) ==="

            # Wait for DNS (network-online can fire before the resolver answers)
            for i in $(seq 1 60); do
              getent ahostsv4 get.k3s.io >/dev/null && break
              echo "waiting for DNS... ($i/60)"
              sleep 5
            done

            curl -sfL --retry 5 --retry-delay 5 --retry-all-errors https://get.k3s.io | INSTALL_K3S_EXEC="server --write-kubeconfig-mode 644 --tls-san ${var.k3s_master_ip} --node-name k3s-master" sh -

            # kubeconfig for the regular user, pointing at the LAN IP
            mkdir -p /home/${var.k3s_master_username}/.kube
            cp /etc/rancher/k3s/k3s.yaml /home/${var.k3s_master_username}/.kube/config
            sed -i 's/127.0.0.1/${var.k3s_master_ip}/g' /home/${var.k3s_master_username}/.kube/config
            chown -R ${var.k3s_master_username}:${var.k3s_master_username} /home/${var.k3s_master_username}/.kube
            chmod 600 /home/${var.k3s_master_username}/.kube/config

            # Let the user read the join token (used by k3s_worker_join.sh over SSH)
            chmod 640 /var/lib/rancher/k3s/server/node-token
            chown root:${var.k3s_master_username} /var/lib/rancher/k3s/server/node-token

            until /usr/local/bin/kubectl get nodes 2>/dev/null | grep -q " Ready"; do sleep 5; done
            touch /var/lib/k3s-firstboot.done
            echo "=== k3s ready: $(date) ==="

        # Stage 2: run the script once, after the reboot
        - path: /etc/systemd/system/k3s-firstboot.service
          permissions: '0644'
          content: |
            [Unit]
            Description=Install k3s on first boot after cloud-init
            Wants=network-online.target NetworkManager-wait-online.service
            After=network-online.target NetworkManager-wait-online.service
            ConditionPathExists=!/var/lib/k3s-firstboot.done

            [Service]
            Type=oneshot
            ExecStart=/usr/local/sbin/k3s-firstboot.sh
            RemainAfterExit=yes
            TimeoutStartSec=20min
            Restart=on-failure
            RestartSec=30

            [Install]
            WantedBy=multi-user.target

      runcmd:
        - hostnamectl set-hostname k3s-master
        - for c in $(nmcli -g UUID connection show); do nmcli connection modify "$c" ipv6.method disabled; done
        - sysctl --system
        - systemctl enable --now qemu-guest-agent
        - systemctl enable iscsid
        - systemctl daemon-reload
        - systemctl enable k3s-firstboot.service

      # Reboot into the upgraded kernel so its modules match; stage 2 runs on this boot.
      power_state:
        mode: reboot
        message: "Rebooting to load new kernel before installing k3s"
        timeout: 60
        condition: true
    EOT
  }
}

resource "local_file" "k3s_worker_join" {
  filename        = "${path.module}/k3s_worker_join.sh"
  file_permission = "0755"
  content         = <<-EOT
    #!/usr/bin/env bash
    # Run this ON the new worker node (Rocky Linux 10).
    set -euo pipefail
    MASTER_IP="${var.k3s_master_ip}"
    WORKER_NAME="$${1:-$(hostname)}"

    # 1. Kernel modules: kube-proxy/flannel need netfilter extensions missing from minimal images
    if ! sudo modprobe xt_comment 2>/dev/null; then
      echo ">>> Installing kernel modules..."
      sudo dnf install -y kernel-modules kernel-modules-extra
      echo ">>> Done. Reboot this node, then run this script again."
      exit 1
    fi
    printf 'br_netfilter\noverlay\n' | sudo tee /etc/modules-load.d/k3s.conf >/dev/null
    sudo modprobe br_netfilter
    sudo modprobe overlay

    # 2. Disable IPv6 (same as master: keep all traffic and DNS going through pfSense)
    printf 'net.ipv6.conf.all.disable_ipv6 = 1\nnet.ipv6.conf.default.disable_ipv6 = 1\nnet.ipv6.conf.lo.disable_ipv6 = 0\n' | sudo tee /etc/sysctl.d/99-disable-ipv6.conf >/dev/null
    printf '[connection]\nipv6.method=disabled\n' | sudo tee /etc/NetworkManager/conf.d/90-disable-ipv6.conf >/dev/null
    for c in $(nmcli -g UUID connection show); do sudo nmcli connection modify "$c" ipv6.method disabled; done
    sudo sysctl --system >/dev/null
    sudo systemctl reload NetworkManager

    # Wait until DNS answers over IPv4
    until getent ahostsv4 get.k3s.io >/dev/null; do echo "waiting for DNS..."; sleep 5; done

    # 3. Local registry mirror (same as master)
    sudo mkdir -p /etc/rancher/k3s
    sudo tee /etc/rancher/k3s/registries.yaml >/dev/null <<REG
    mirrors:
      "${var.registry_ip}:5000":
        endpoint:
          - "http://${var.registry_ip}:5000"
    REG

    # 4. Join the cluster
    TOKEN=$(ssh -o StrictHostKeyChecking=no ${var.k3s_master_username}@$MASTER_IP "cat /var/lib/rancher/k3s/server/node-token")
    curl -sfL https://get.k3s.io | K3S_TOKEN="$TOKEN" K3S_URL="https://$MASTER_IP:6443" INSTALL_K3S_EXEC="agent --node-name $WORKER_NAME --node-label role=worker" sh -
  EOT
}
