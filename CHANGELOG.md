# Changelog

All notable changes to this collection are documented here. Versions follow [Semantic Versioning](https://semver.org): breaking changes raise the major version.

## Unreleased

### New

- `host_security`: `host_security_login_alert_urls` reports every SSH login, for example to ntfy or Healthchecks.io. If a new login doesn't work after this change, the server goes back by itself. It is off by default.
- `host_security`: `host_security_ssh_public_keys_exclusive` removes all SSH keys that are not in `host_security_ssh_public_keys`, and brings them back if a new login fails. It is off by default.
- `linux_baseline`: `linux_baseline_automatic_reboot` restarts the server at `linux_baseline_automatic_reboot_time` if an automatic update needs it. It is off by default.

### Fixed

- `host_security`: with a new SSH port, an error later in the run could lock you out, because the firewall already used the new port and sshd didn't. Now sshd changes first, and the firewall closes the old port after that.
- `host_security`: on Ubuntu 22.10 and later, a new SSH port had no effect, but the firewall blocked the old one. There, systemd listens on the port, and it is now restarted, too.

## v2.2.0

No variable was renamed or removed. But the playbook `ssh_through_wireguard` is stricter now. Before you run it again on a server that already uses it:

- Public services such as a website need a UFW rule, for example in `host_security_ufw_public_ports`. All other incoming traffic is now blocked.
- Remove your own UFW rules that allow SSH without the tunnel. The run fails as long as public SSH is open.
- Root or the admin needs a password, see "New Checks".
- Run the playbook on the computer that has the tunnel. It needs `ssh-keyscan` and a direct connection to the public address.

### Fixed

- `ssh_through_wireguard`: public SSH could stay open without a message, because of a UFW rule such as `allow OpenSSH` or a default of "allow" for incoming traffic. The playbook now sets this default to deny, so public services need a rule. It ends with a check from your computer that SSH only answers in the tunnel. It doesn't delete rules of your own, but names them.
- `ssh_through_wireguard`: the tunnel could not work on a server with active UFW if `host_security_ufw_public_ports` had the WireGuard port.
- `ssh_through_wireguard`: if no login works, the message has the reasons.
- `host_security`: if a run was interrupted before the reload of sshd, no later run reloaded it, and the hardening had no effect.
- `wireguard_mesh`: a wrong endpoint of one server took down the tunnels of all others, because each restarted with a configuration that WireGuard can't load. Now a server loads a new configuration into the running tunnel first, and keeps the old one if that fails.
- `wireguard_mesh`: a new or removed member no longer restarts the tunnel of every server. Only another address or MTU of the server itself does.

### New Checks

- `ssh_through_wireguard`: neither root nor the admin has a password, so nobody could log in to the web console if the tunnel breaks. Set `host_security_admin_password_hash` once, or `bumsible_no_console_login=true` if you have another way in.
- `wireguard_mesh`: an endpoint has no port, the `wireguard_mesh_public_key` of a host that is not part of the run is invalid or used twice, or the subnet prefix or MTU can't work.

## v2.1.0

### New

- Playbook `ssh_through_wireguard`: SSH only through WireGuard. Public SSH stays open until a login through the tunnel has worked.
- `wireguard_mesh`: members that Ansible doesn't manage, such as laptops, in the group `wireguard_mesh_clients`. Each gets a configuration file without its private key.
- `host_security`: `host_security_ssh_interface` allows SSH only on one interface, and `host_security_admin_password_hash` sets a password for the admin.
- `linux_baseline`: `linux_baseline_automatic_updates` installs security updates automatically. It is off by default.

### Fixed

- `wireguard_mesh`: if a run was interrupted before the restart of the tunnel, no later run restarted it, and a removed member could still connect.

### New Checks

These stop a run before it causes damage. Before, it would have gone through:

- `host_security`: nobody could become root after the hardening, because the password that `su` or `sudo` needs is not set.
- `wireguard_mesh`: an address is invalid or used twice, or the run would replace the key of the connection it uses.

## v2.0.0

### Breaking Changes

All role variables now start with the name of their role, as Ansible recommends. The old names no longer have any effect, so rename them **before** you run the roles again. Otherwise, `host_security` uses its defaults, for example SSH port 22 and the login user `ops`.

| Role | Old name | New name |
| --- | --- | --- |
| `host_security` | `admin_user` | `host_security_admin_user` |
| `host_security` | `login_user` | `host_security_login_user` |
| `host_security` | `admin_sudo_nopasswd` | `host_security_admin_sudo_nopasswd` |
| `host_security` | `ssh_port` | `host_security_ssh_port` |
| `host_security` | `ssh_public_keys` | `host_security_ssh_public_keys` |
| `host_security` | `allow_password_auth` | `host_security_allow_password_auth` |
| `host_security` | `permit_root_login` | `host_security_permit_root_login` |
| `host_security` | `ssh_allow_admin_login` | `host_security_ssh_allow_admin_login` |
| `host_security` | `ufw_enabled` | `host_security_ufw_enabled` |
| `wireguard_mesh` | `wireguard_ip` | `wireguard_mesh_ip` |
| `wireguard_mesh` | `wireguard_public_endpoint` | `wireguard_mesh_public_endpoint` |

## v1.0.0

First release, with the roles `host_security`, `linux_baseline`, `wireguard_mesh`, `lxc_nested_containers` and `k3s`.
