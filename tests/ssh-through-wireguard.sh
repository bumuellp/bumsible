#!/usr/bin/env bash
# Runs the playbook ssh_through_wireguard against a throwaway Debian container. A second container is
# the laptop, and all SSH connections go through it. Needs docker, ansible and the kernel module of
# WireGuard.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
name="bumsible-test-$$"
laptop="$name-laptop"
trap 'docker rm -f "$name" "$laptop" >/dev/null 2>&1; docker network rm "$name" >/dev/null 2>&1; rm -rf "$work"' EXIT

fail() {
	echo "FAILED: $*" >&2
	exit 1
}

on_server() {
	docker exec "$name" "$@"
}

on_laptop() {
	docker exec -i "$laptop" "$@"
}

docker build -q -t bumsible-test - >/dev/null <<-EOF
	FROM debian:13
	# The roles need most of these. Installing them here saves two minutes per test
	RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends systemd systemd-sysv dbus python3 sudo \
		openssh-server iproute2 iptables wireguard-tools ufw netcat-openbsd >/dev/null
	CMD ["/sbin/init"]
EOF
# Its own network, so that the server keeps its address after a reboot
docker network create "$name" >/dev/null
docker run -d --name "$name" --network "$name" --privileged --tmpfs /run --tmpfs /tmp --memory 1g bumsible-test >/dev/null
docker run -d --name "$laptop" --network "$name" --cap-add NET_ADMIN --memory 256m bumsible-test sleep infinity >/dev/null
public="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$name")"

ssh-keygen -q -t ed25519 -N '' -f "$work/ssh"
# Some providers don't allow a login as root
docker exec -i "$name" sh -c 'useradd -m debian && echo "debian ALL=(ALL) NOPASSWD:ALL" >/etc/sudoers.d/debian &&
	mkdir ~debian/.ssh && cat >~debian/.ssh/authorized_keys && chown -R debian: ~debian/.ssh' <"$work/ssh.pub"
echo test-password >"$work/password"

new_laptop_key() {
	on_laptop sh -c 'umask 077 && mkdir -p /etc/wireguard && cd /etc/wireguard && wg genkey | tee home.key | wg pubkey'
}

# inventory <public key of the laptop> [another line for the clients]
inventory() {
	cat >"$work/inventory" <<-EOF
		[servers]
		server ansible_host=$public wireguard_mesh_ip=10.200.0.1 wireguard_mesh_public_endpoint=$public:51820
		[wireguard_mesh_clients]
		laptop wireguard_mesh_ip=10.200.0.2 wireguard_mesh_public_key=$1
		${2:-}
		[wireguard_mesh:children]
		servers
		wireguard_mesh_clients
	EOF
}

mkdir "$work/group_vars"
# UFW is off in containers by default. The SSH port changes, so the way in does, too
cat >"$work/group_vars/servers.yml" <<-EOF
	host_security_manage_ufw: true
	host_security_ssh_interface: wg0
	host_security_ssh_port: 2222
	host_security_admin_user: admin
	host_security_login_user: admin
	host_security_admin_sudo_nopasswd: false
	host_security_ssh_public_keys: ["$(cat "$work/ssh.pub")"]
	host_security_ufw_public_ports: [{port: 51820, proto: udp}]
EOF
# The laptop is the computer that runs the playbook, so its look at the public address starts there, too
mkdir "$work/bin"
# It waits one second for closed ports instead of five
printf '#!/bin/sh\nshift 2\nexec docker exec %s ssh-keyscan -T 1 "$@"\n' "$laptop" >"$work/bin/ssh-keyscan"
chmod +x "$work/bin/ssh-keyscan"
export PATH="$work/bin:$PATH"

export ANSIBLE_PIPELINING=True                 # much faster
downloaded="$HOME/.cache/bumsible-collections" # kept, because downloading them takes a minute
export ANSIBLE_COLLECTIONS_PATH="$work/collections:$downloaded"
export ANSIBLE_SSH_CONTROL_PATH_DIR="$work/ssh-connections"
export ANSIBLE_SSH_EXTRA_ARGS="-o ProxyCommand='docker exec -i $laptop nc %h %p' -o IdentityFile=$work/ssh \
	-o IdentitiesOnly=yes -o UserKnownHostsFile=$work/known-hosts -o StrictHostKeyChecking=accept-new"
{
	ansible-galaxy collection install -r "$here/requirements.yml" -p "$downloaded" &&
		ansible-galaxy collection build "$here/.." --output-path "$work" &&
		ansible-galaxy collection install --no-deps "$work"/*.tar.gz -p "$work/collections"
} >"$work/log" 2>&1 || fail "$(tail -20 "$work/log")"

playbook() {
	exec setsid ansible-playbook bumuellp.bumsible.ssh_through_wireguard -i "$work/inventory" \
		--become-password-file "$work/password" "$@" >"$work/log" 2>&1
}

run_playbook() {
	(playbook "$@") || fail "$(tail -40 "$work/log")"
}

# Runs the playbook, which has to fail with this text
playbook_refuses() {
	if (playbook "${@:2}"); then fail "the playbook should have failed: $1"; fi
	tr -s ' \n' ' ' <"$work/log" | grep -q "$1" || fail "it failed for another reason: $(tail -40 "$work/log")"
}

reachable() {
	on_laptop timeout 5 nc -z "$1" "$2" 2>/dev/null
}

only_through_the_tunnel() {
	reachable 10.200.0.1 2222 || fail "no SSH through the tunnel"
	if reachable "$public" 2222 || reachable "$public" 22; then fail "SSH is reachable without the tunnel"; fi
}

first_user=(-e bumsible_first_user=debian)
password=("${first_user[@]}" -e "host_security_admin_password_hash=$(openssl passwd -6 -stdin <"$work/password")")

echo "Without a real key of a laptop or a port of an endpoint, nothing is changed"
inventory PUBLIC_KEY_OF_THE_LAPTOP "other wireguard_mesh_ip=10.200.0.3 wireguard_mesh_public_endpoint=203.0.113.5"
playbook_refuses 'PUBLIC_KEY_OF_THE_LAPTOP.*203\.0\.113\.5' "${password[@]}"
if on_server id admin 2>/dev/null; then fail "it has already changed something"; fi

echo "Without a password, nobody could become root: SSH stays open"
key="$(new_laptop_key)"
inventory "$key"
playbook_refuses "admin has no password" "${first_user[@]}"
reachable "$public" 22 || fail "SSH was closed"

echo "Without a password, nobody could use the web console, even if sudo needs none"
on_server sh -c 'ufw allow 22/tcp && ufw --force enable' >/dev/null # from now on, the tunnel needs a rule
playbook_refuses "Neither root nor admin has a password" "${first_user[@]}" -e host_security_admin_sudo_nopasswd=true
reachable "$public" 22 || fail "SSH was closed"

echo "The tunnel doesn't work: SSH stays open"
playbook_refuses "timed out waiting for ping" "${password[@]}"
reachable "$public" 22 || fail "SSH was closed before the tunnel worked"

echo "The same again, now with the configuration that the playbook has written"
on_laptop sh -c 'cat >/etc/wireguard/home.conf && wg-quick up home 2>&1' <"$work/wireguard-laptop.conf" >"$work/log" ||
	fail "the tunnel does not start: $(cat "$work/log")"
run_playbook "${password[@]}"
only_through_the_tunnel
sshd="$(on_server sshd -T)" # not piped: grep would stop reading early, and that counts as an error here
grep -qx 'passwordauthentication no' <<<"$sshd" || fail "SSH accepts passwords"
grep -qx 'permitrootlogin no' <<<"$sshd" || fail "root can log in"
grep -qx 'allowusers admin' <<<"$sshd" || fail "other users can log in"

echo "The same command again comes through the tunnel and changes nothing"
run_playbook
grep -Eq 'changed=0 ' "$work/log" || fail "$(grep -B1 -A3 '^changed' "$work/log")"
grep -A1 'Wait until the tunnel is started' "$work/log" | grep -q '^skipping' || fail "it asks for a tunnel that already runs"

echo "A run was interrupted before it restarted the tunnel and reloaded sshd: the next one does both"
on_server touch /etc/ssh/sshd_config.d/00-bumsible-hardening.conf
removed="$(on_laptop sh -c 'wg genkey | wg pubkey')"
on_server wg set wg0 peer "$removed" allowed-ips 10.200.0.9/32
on_server ip link set wg0 mtu 1300
run_playbook
on_server ip link show wg0 | grep -q ' mtu 1420 ' || fail "the tunnel has the old MTU"
if on_server wg show wg0 peers | grep -q "$removed"; then fail "a removed laptop can still connect"; fi
[ -z "$(on_server find /etc/ssh/sshd_config.d -name '00-*' -newer /run/sshd.pid)" ] || fail "sshd was not reloaded"

echo "A second laptop, with an address that needs a route: the tunnel goes on without a restart"
interface="$(on_server cat /sys/class/net/wg0/ifindex)" # a restart creates a new one
second="$(on_laptop sh -c 'wg genkey | wg pubkey')"
inventory "$key" "second wireguard_mesh_ip=10.201.0.3 wireguard_mesh_public_key=$second"
run_playbook
on_server wg show wg0 allowed-ips | grep -q "^$second" || fail "the tunnel doesn't know the second laptop"
on_server ip route get 10.201.0.3 | grep -q ' dev wg0 ' || fail "there is no route to the second laptop"
grep -qx "Address = 10.201.0.3/32" "$work/wireguard-second.conf" || fail "the second laptop has no configuration"

echo "An endpoint that doesn't exist: the old tunnel and its file stay"
file="$(on_server sha256sum /etc/wireguard/wg0.conf)"
inventory "$key" "second wireguard_mesh_ip=10.201.0.3 wireguard_mesh_public_key=$second wireguard_mesh_public_endpoint=typo.invalid:51820"
playbook_refuses "typo.invalid:51820"
[ "$(on_server sha256sum /etc/wireguard/wg0.conf)" = "$file" ] || fail "the tunnel would not start after a reboot"
[ "$(on_server cat /sys/class/net/wg0/ifindex)" = "$interface" ] || fail "the tunnel was restarted"
reachable 10.200.0.1 2222 || fail "no SSH through the tunnel"

echo "A run through the tunnel refuses to replace the key it uses"
new="$(new_laptop_key)"
inventory "$new"
playbook_refuses "would lock you out"
on_server wg show wg0 allowed-ips | grep -q "^$key" || fail "the key was replaced"

echo "Lost key: without a way in, the playbook explains what to do"
on_laptop sh -c 'wg-quick down home && wg-quick up home' >/dev/null 2>&1
playbook_refuses "ufw allow 2222/tcp"
grep -q "admin@$public: .*timed out" "$work/log" || fail "it doesn't say why the login failed"

echo "SSH is opened in the web console: the same command repairs the tunnel and closes SSH"
on_server sh -c 'ufw allow 2222/tcp && ufw default allow incoming' >/dev/null
# It doesn't delete rules that may have another purpose, but it notices them
on_server sh -c 'ufw allow from 192.0.2.7 to any port 2222 && ufw allow 2000:3000/tcp' >/dev/null
playbook_refuses "still possible without it (it answers at \[$public\]:2222)"
grep -q 'ufw delete allow from 192.0.2.7 to any port 2222\.' "$work/log" || fail "it doesn't say which rule to delete"
on_server sh -c 'ufw delete allow from 192.0.2.7 to any port 2222 && ufw delete allow 2000:3000/tcp' >/dev/null
only_through_the_tunnel
[ "$(on_server wg show wg0 allowed-ips | cut -f1)" = "$new" ] || fail "the old keys still work"

echo "After a reboot, the tunnel is still the only way in"
docker restart "$name" >/dev/null
timeout 60 sh -c "until docker exec $laptop timeout 5 nc -z 10.200.0.1 2222 2>/dev/null; do sleep 1; done" ||
	fail "no SSH through the tunnel"
only_through_the_tunnel
echo "OK"
