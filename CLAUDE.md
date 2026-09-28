# Homelab

Infrastructure-as-code for a single-node Proxmox homelab: OpenTofu creates the VMs (cloud-init does the
in-guest setup), Ansible does post-provision tasks, and a Helm chart (scaffold for now) targets the k3s cluster.

> **AI-agnostic config:** this `CLAUDE.md` (plus any `.claude/skills`, `.claude/rules`, `.claude/agents`,
> `.claude/settings.json` hooks) is the single source of truth. `AGENTS.md` and `GEMINI.md` are pointers only:
> never copy rules into them. After editing Claude config, run the `ai-agnostic-sync` skill
> (`~/.claude/skills/ai-agnostic-sync/SKILL.md`) so Antigravity/Codex/Gemini stay in sync.

## Working rules

- Version control: **`jj`** (colocated with git, remote `origin` = `github.com:vitran96/homelab`). Use `git` only when jj can't do the job.
- Commit style: Conventional Commits, short lowercase subject (`feat: ...`, `fix: ...`, `refactor: ...`).
- Never install tools or packages without asking. Tool versions are pinned in `mise.toml` (root is `monorepo_root = true`; each subdir has its own `mise.toml`).
- **Never `tofu apply`/`destroy`, run playbooks, or `helm install` against the real lab without the user's explicit yes.** `tofu fmt`, `tofu validate`, `tofu plan`, `helm lint`, `helm template`, `ansible-playbook --syntax-check` are fine.
- Never read out, print, or commit secrets: `opentofu/terraform.tfvars`, `*.tfstate*`, vault password files are git-ignored (see root `.gitignore`). Keep it that way.

## Tools (mise)

| Tool | Version | Where |
|---|---|---|
| OpenTofu (`tofu`) | 1.11.11 (`aqua:opentofu/opentofu`) | root, `opentofu/` |
| Ansible (via pipx) | 14.0.0 | root, `ansible/` |
| Helm | 4.3.0 | root, `helm/` |
| kubectl | 1.36.2 | root, `helm/` |

`homelab.code-workspace` opens root + `ansible/` + `opentofu/` + `helm/` as VS Code folders.

## Layout

```
opentofu/   Proxmox VMs (bpg/proxmox provider ~> 0.66), one file per VM: vm_<name>.tf
ansible/    ansible.cfg, inventory, *.ansible.yml playbooks, requirements.yml (ansible.posix)
helm/       Chart "helm" — untouched `helm create` scaffold (nginx), not yet wired to anything
mise.toml   root tool pins
terraform.tfstate   stray empty state at repo root (ignored); the real state is opentofu/terraform.tfstate
```

## Network / VM map

LAN `192.168.1.0/24`, gateway `192.168.1.1` (ISP router), Proxmox API at `https://192.168.1.150:8006` (per tfvars example),
node `pve`, single bridge `vmbr0`, disks on `local-lvm`, snippets/ISOs/images on `local`.
VM DNS = pfSense `192.168.1.151` then `192.168.1.1`.

| VM | VMID | IP | Service | Guest OS / setup |
|---|---|---|---|---|
| pfsense | 200 (`vmid_base`) | .151 | firewall/DNS (ad-block planned) | pfSense ISO, **manual console install**, no cloud-init, no guest agent |
| gitea | 201 | .152 | Gitea 1.27.0 `:3000` (systemd, binary) | Rocky clone, cloud-init; finish setup in web UI |
| k3s-master | 202 | .153 | k3s server `:6443` | Rocky clone, 2-stage boot (see below) |
| registry | 203 | .154 | CNCF Distribution 3.1.1 `:5000`, plain HTTP | Rocky clone, cloud-init |
| jenkins | 204 | .155 | Jenkins WAR 2.568.1 on Oracle JDK 25, `:8080` | Rocky clone; also podman, podman-docker, podman-compose, kubectl, helm |
| vault | 205 | .156 | HashiCorp Vault 2.1.0 `:8200`, file storage, TLS off | Rocky clone; needs manual `vault operator init` / unseal |
| rocky-9-template | 9000 | dhcp | clone source (template) | Downloads **Rocky 10** GenericCloud qcow2 (names still say "rocky-9") |

k3s workers are external machines: `tofu` writes `opentofu/k3s_worker_join.sh` (git-ignored), run it on the worker.
Removed/past VMs (see `jj log`): ZeroTier/OpenVPN VM (replaced by pfSense), Tailscale VM (`vm_tailscale.tf`, removed).

### Per-VM pattern (copy this when adding a VM)

Each `vm_<name>.tf` = `proxmox_virtual_environment_vm` (full clone of template 9000, `cpu.type = "host"`, virtio NIC on
`var.network_bridge_lan`, `scsi0` disk with discard+iothread, static IP via `initialization.ip_config`, `agent { enabled = true }`)
+ a `proxmox_virtual_environment_file` snippet (`content_type = "snippets"`, datastore `local`) holding the cloud-init
`user_data`. Per-VM variables in `variables.tf`: `<name>_ip`, `<name>_username`, `<name>_password`. Add the VM to
`output "vm_summary"` in `outputs.tf`. Next free: VMID `vmid_base + 6` (206), IP `.157`.
Cloud-init runs on Rocky (dnf, SELinux): `restorecon` binaries placed in `/usr/local/bin` or `/opt`, use `wheel` for sudo.
Heredocs inside `<<-EOT` are Terraform templates: escape shell `${...}` as `$${...}`.

### k3s master boot

Stage 1 (cloud-init): packages incl. `kernel-modules(-extra)`, `iscsi-initiator-utils` (for Longhorn later), `nfs-utils`;
writes `br_netfilter`/`overlay` module load, **disables IPv6** (sysctl + NetworkManager; ISP RAs bypass pfSense otherwise),
`/etc/rancher/k3s/registries.yaml` mirror for the local registry, then reboots into the upgraded kernel.
Stage 2 (`k3s-firstboot.service`, once): waits for DNS, installs k3s (`--tls-san 192.168.1.153`), copies kubeconfig
to `~k3s-master/.kube/config` pointing at the LAN IP. Log: `/var/log/k3s-firstboot.log`.

## Commands

```sh
cd opentofu
cp terraform.tfvars.example terraform.tfvars     # fill in API token, ssh_public_key
tofu init && tofu fmt && tofu validate && tofu plan
tofu apply -target=proxmox_virtual_environment_vm.<name>   # user runs/approves; targeted applies are the norm
tofu output vm_summary

cd ansible
ansible-galaxy collection install -r requirements.yml
ansible-playbook --syntax-check deploy-ssh-keys.ansible.yml

cd helm && helm lint . && helm template .
```

pfSense needs its ISO at `opentofu/iso/pfsense.iso` (`var.pfsense_iso_path`, folder absent / not committed).

## Ansible

- `deploy-ssh-keys.ansible.yml`: authorises local `~/.ssh/id_ed25519.pub` for `k3s-master` on `ssh_servers`, and copies the
  **private** key to `jenkins` on `ssh_clients` (so Jenkins can SSH to k3s).
- `deploy-kubeconfig.ansible.yml`: copies local `~/.kube/config` to `jenkins` on `target_servers`.
- `inventory` only defines `[firewalls]` (pfSense via `httpapi`, placeholder password). The groups the playbooks target
  (`ssh_servers`, `ssh_clients`, `target_servers`) **are not defined yet**: pass `-i` or add them before running.

## Known issues / open work (verify before fixing; ask before big changes)

- Default VM passwords are `password123` in `variables.tf`; Vault is HTTP + file backend + `disable_mlock`. Fine for a lab, flag before exposing anything.
- `ansible/inventory` has a plaintext password placeholder; move to Ansible Vault (password files already ignored).
- Gitea and registry cloud-init use Debian-isms on Rocky (`groups: sudo`, `adduser --gecos --disabled-password`): the cloud-init `users:` block already creates the user, so these `runcmd` lines just fail harmlessly. k3s/vault use `wheel` correctly.
- Only `registry` clones via `proxmox_virtual_environment_vm.rocky_template.vm_id` (real dependency); the others use `var.rocky_template_vmid` (no ordering on a fresh apply).
- `outputs.tf` lists Jenkins URL as `:5000`; Jenkins listens on `:8080`. `vmid_base` description and tfvars example comments are outdated (mention openclaw, k3s Jenkins/Headlamp NodePorts).
- Rocky template: image file and VM name say `rocky-9`, URL is Rocky 10.
- `helm/` is the default scaffold (chart name `helm`, image `nginx`); rename and give it a real app before using.
- No CI, no tests, no remote tofu state backend (local state only: back it up).
