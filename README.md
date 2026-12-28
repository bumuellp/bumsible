# bumuellp.bumsible

Reusable Ansible collection providing atomic, environment-agnostic roles and composable playbooks for Linux host hardening, WireGuard full-mesh networking, LXC nested container prerequisites, and K3s clusters.

## Installation

Add `bumuellp.bumsible` to your `requirements.yml`:

```yaml
collections:
  - name: https://github.com/bumuellp/bumsible.git
    type: git
    version: v2.2.0
```

Pin a release tag, because a new major version can rename variables. The [changelog](CHANGELOG.md) lists the breaking changes.

Install with:

```bash
ansible-galaxy collection install -r requirements.yml
```

## Roles

| Role | Purpose |
| --- | --- |
| `bumuellp.bumsible.host_security` | SSH hardening, admin/login user provisioning, and opt-in UFW firewall rules (auto-skipped inside containers), optionally with SSH on one interface only. |
| `bumuellp.bumsible.linux_baseline` | Baseline OS package installation, configurable kernel `sysctl` drop-ins, and opt-in automatic security updates (Debian family). |
| `bumuellp.bumsible.wireguard_mesh` | Full-mesh WireGuard (`wg0`) key generation, peer discovery across an inventory group, configuration files for clients such as laptops, and conditional kernel module loading. |
| `bumuellp.bumsible.lxc_nested_containers` | Early-boot systemd unit inside LXC containers for `/dev/kmsg` -> `/dev/console` symlink, `mount --make-rshared /`, and optional device node inspection. |
| `bumuellp.bumsible.k3s` | Unified K3s installer supporting `k3s_mode: server` and `k3s_mode: agent`, token discovery, optional `LimitMEMLOCK=infinity`, and kubeconfig fetch. |

Each role defines its full variable contract in `meta/argument_specs.yml`.

## Reusable Playbooks

You can import the collection's built-in playbooks directly from your infrastructure repository or compose the roles in your own playbooks:

- `bumuellp.bumsible.harden_host` — applies `host_security` and `linux_baseline`.
- `bumuellp.bumsible.wireguard_mesh` — configures `wireguard_mesh` across the `wireguard_mesh` group (or `-e target_hosts=...`).
- `bumuellp.bumsible.ssh_through_wireguard` — makes servers reachable over SSH only through WireGuard, see [below](#ssh-only-through-wireguard).
- `bumuellp.bumsible.k3s_cluster` — prepares `k3s_cluster` nodes (`linux_baseline` + `lxc_nested_containers`), bootstraps `k3s_servers`, and joins `k3s_agents`.

Example composition in an infrastructure repo:

```yaml
- name: Harden hosts
  ansible.builtin.import_playbook: bumuellp.bumsible.harden_host
```

### Optional pre/post hooks

The other playbooks accept optional task files via extra vars, included in `pre_tasks` (after fact gathering, before roles) and `post_tasks`:

```bash
ansible-playbook bumuellp.bumsible.harden_host -e bumsible_pre_tasks_file=my_pre.yml -e bumsible_post_tasks_file=my_post.yml
```

In `k3s_cluster`, the pre-hook runs on the first play (`k3s_cluster` node preparation) and the post-hook runs on the final `k3s_cluster` play (covering both servers and agents).

### SSH only through WireGuard

`ssh_through_wireguard` opens the tunnel, logs in through it, and only then closes public SSH. If anything fails before that, public SSH stays open. At the end, it checks from your computer that SSH only answers in the tunnel. It needs UFW, so it doesn't work inside containers.

1. **Create the key of your computer.** It never leaves the computer, only the public key that this prints goes into the inventory. `home` is the name of the tunnel and up to you:

   ```bash
   sudo apt install wireguard-tools
   sudo sh -c 'umask 077 && cd /etc/wireguard && wg genkey | tee home.key | wg pubkey'
   ```

2. **Write the inventory:**

   ```ini
   [servers]
   web ansible_host=203.0.113.10 wireguard_mesh_ip=10.200.0.1 wireguard_mesh_public_endpoint=203.0.113.10:51820

   [servers:vars]
   host_security_ssh_interface=wg0
   host_security_login_user=admin
   host_security_ssh_public_keys=["ssh-ed25519 ..."]
   wireguard_mesh_client_interface=home

   [wireguard_mesh_clients]
   laptop wireguard_mesh_ip=10.200.0.2 wireguard_mesh_public_key=...

   [wireguard_mesh:children]
   servers
   wireguard_mesh_clients
   ```

3. **Run the playbook.** The first run also sets a password for `host_security_admin_user`, which you choose here. It is for the web console of your provider, your way in if the tunnel breaks. SSH doesn't accept it.

   ```bash
   ansible-playbook -i inventory.ini bumuellp.bumsible.ssh_through_wireguard \
     -e "host_security_admin_password_hash=$(openssl passwd -6)"
   ```

   Later, for every change:

   ```bash
   ansible-playbook -i inventory.ini bumuellp.bumsible.ssh_through_wireguard
   ```

   It tries the tunnel, then public SSH, then `root` on port 22 of a fresh server. If your provider uses another first login, add `-e bumsible_first_user=debian`. On the first run, it waits in the middle until you have started the tunnel, and shows the commands. The configuration files `wireguard-<name>.conf` next to the inventory contain no private keys.

Good to know:

- **A password is required,** for root or the admin. If you have another way in without the tunnel, for example a rescue system, you can set `bumsible_no_console_login=True` instead.
- **Sudo with a password:** set `host_security_admin_sudo_nopasswd=False` and add `-K`.
- **Your own UFW rules:** the playbook sets the default for incoming traffic to deny, so every public service needs a rule, for example in `host_security_ufw_public_ports`. It only deletes the rule `allow 22/tcp` (or your SSH port). If another one still allows SSH, such as `allow OpenSSH`, it fails and tells you which one to delete.
- **Check of the public address:** it needs `ssh-keyscan` and a direct connection, so run the playbook on the computer that has the tunnel. `ansible_host` has to be the public address or the one in the tunnel, not a name that leads into the tunnel.
- **New computer:** add a line to `wireguard_mesh_clients` and run the playbook from the old one. The tunnel goes on meanwhile: it only restarts, for some seconds, if its own address or MTU changes. The playbook refuses to replace the key of the computer that it runs from.
- **Lost key or broken tunnel:** log in to the web console and run `ufw allow 22/tcp`, or your SSH port. Then correct the inventory and run the playbook: it repairs the tunnel and closes the port again.
- **Your own plays:** import the playbook first. Plays after it use the tunnel.
- **Firewall of the provider:** if there is one, it has to allow the WireGuard port (UDP).
- **A typo in the inventory** doesn't break a running tunnel. Every server loads the new configuration before it saves it. If WireGuard refuses it, for example because the name of an endpoint doesn't exist, the run fails and the old configuration stays.
- **Hosts that are not part of the run,** such as a server without a public address, need `wireguard_mesh_public_key` in the inventory.

### Access patterns for restricted login users

- **Jump hosts**: set `ansible_ssh_common_args='-o ProxyJump=user@bastion:port'` in inventory; no playbook changes needed.
- **Login user without sudo**: set `ansible_become_method=su` (and `ansible_become_user=root`) for those hosts and supply the root password via `-K` or Ansible Vault. Alternatively, set `host_security_ssh_allow_admin_login=true` and connect as `host_security_admin_user` with `sudo`.
- **Boolean variables in INI inventories**: use `True`/`False`, because lowercase `true`/`false` are parsed as strings.

## Tests

`ansible-test` checks the syntax and runs `tests/run-*.yml` twice in a container. `tests/ssh-through-wireguard.sh` runs the whole way of a server and a laptop, including a broken tunnel, a lost key and a reboot. It takes some minutes and needs Docker, Ansible and the kernel module of WireGuard.
