# Changelog

All notable changes to this collection are documented here. Versions follow [Semantic Versioning](https://semver.org): breaking changes raise the major version.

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
