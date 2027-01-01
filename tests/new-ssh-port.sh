#!/usr/bin/env bash
# Runs the playbook harden_host with UFW and another SSH port against a throwaway container. IMAGE is another
# distribution than Debian: since Ubuntu 22.10, systemd listens on the SSH port. Needs docker and ansible.
set -euo pipefail

# shellcheck source=tests/common.sh
. "$(dirname "$0")/common.sh"
playbook=bumuellp.bumsible.harden_host
options=()

cat >"$work/inventory" <<-EOF
	server ansible_host=$public ansible_user=debian
	[all:vars]
	host_security_manage_ufw=true
	host_security_admin_user=admin
	host_security_login_user=admin
	host_security_ssh_port=2222
	host_security_ssh_public_keys=["$(cat "$work/ssh.pub")"]
EOF

answers() {
	on_laptop sh -c "nc -w 3 $public $1 </dev/null" | grep -q SSH
}

log_in() {
	ssh -n -o ProxyCommand="docker exec -i $laptop nc -N %h %p" -i "$work/ssh" -o IdentitiesOnly=yes \
		-o UserKnownHostsFile="$work/known-hosts" -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR \
		-p 2222 "admin@$public" true
}

on_server sh -c 'until systemctl is-system-running 2>/dev/null | grep -Eq "running|degraded"; do sleep 0.2; done'
answers 22 || fail "the test is wrong, SSH doesn't answer on port 22"

echo "The run fails after SSH was changed: the new port works already"
playbook_refuses 'a time such as .*04:00' -e linux_baseline_automatic_updates=true -e linux_baseline_automatic_reboot=true \
	-e '{linux_baseline_automatic_reboot_time: "4:30"}'
log_in || fail "no login is possible"
on_server ufw status | grep -q 'Status: active' || fail "the test is wrong, UFW is off"
if answers 22; then fail "the old port is still open"; fi

echo "The next run uses the new port and finishes, and another one changes nothing"
run_playbook -e ansible_port=2222 -e ansible_user=admin
log_in || fail "no login is possible"
run_playbook -e ansible_port=2222 -e ansible_user=admin
grep -Eq 'changed=0 ' "$work/log" || fail "$(grep -B1 -A3 '^changed' "$work/log")"
echo "OK"
