#!/usr/bin/env bash
# Runs the playbook harden_host against a throwaway Debian container and breaks the changes that could
# lock somebody out. Needs docker and ansible.
set -euo pipefail

# shellcheck source=tests/common.sh
. "$(dirname "$0")/common.sh"
playbook=bumuellp.bumsible.harden_host
options=()

# UFW is off in containers, and here it would only cost time
cat >"$work/inventory" <<-EOF
	server ansible_host=$public ansible_user=admin
	[all:vars]
	host_security_admin_user=admin
	host_security_login_user=admin
	host_security_ssh_public_keys=["$(cat "$work/ssh.pub")"]
EOF
alert=(-e "{host_security_login_alert_urls: ['http://$laptop:8000/secret/fail', 'http://$laptop:8000/secret']}")

on_laptop sh -c 'cat >/srv/listen.py' <<-'EOF'
	import http.server

	class Handler(http.server.BaseHTTPRequestHandler):
	    def do_POST(self):
	        body = self.rfile.read(int(self.headers["Content-Length"])).decode()
	        print(self.path, body, file=open("/srv/alerts", "a"))
	        self.send_response(200)
	        self.end_headers()

	http.server.HTTPServer(("", 8000), Handler).serve_forever()
EOF
docker exec -d "$laptop" python3 /srv/listen.py

# log_in <command> [seconds] [key]
log_in() {
	timeout "${2:-20}" ssh -n -o ProxyCommand="docker exec -i $laptop nc -N %h %p" -i "${3:-$work/ssh}" -o IdentitiesOnly=yes \
		-o UserKnownHostsFile="$work/known-hosts" -o LogLevel=ERROR "admin@$public" "$1"
}

wait_for() {
	local end=$((SECONDS + $1))
	until "${@:2}"; do
		((SECONDS < end)) || fail "not within $1 seconds: ${*:2}"
		sleep 0.5
	done
}

alerts() {
	on_laptop sh -c 'cat /srv/alerts 2>/dev/null || true'
}

file_has() {
	on_server grep -q "$2" "$1"
}

file_has_not() {
	! file_has "$@"
}

logins_hang() {
	file_has /etc/pam.d/sshd 'tail -f'
}

timer_is_done() {
	! on_server systemctl is-enabled -q bumsible-undo.timer 2>/dev/null
}

nobody_is_logged_in() {
	[ -z "$(on_server users)" ]
}

somebody_is_logged_in() {
	[ -n "$(on_server users)" ]
}

timer_is_off() {
	if on_server systemctl is-active -q bumsible-undo.timer; then fail "the timer still runs"; fi
	if on_server systemctl is-enabled -q bumsible-undo.timer; then fail "the timer would start again after a reboot"; fi
	if on_server test -e /var/lib/bumsible-undo.tar; then fail "the old files are still saved"; fi
}

# Starts the playbook and stops it, together with its connection, as soon as <command> succeeds
interrupt_run_when() {
	(playbook "${@:2}") &
	wait_for 120 "$1"
	pkill -f "$work/ssh"
	pkill -f "$work/inventory" || true
	wait || true
}

echo "A fresh server, without any of the options"
run_playbook -e ansible_user=debian
pam="$(on_server sha256sum /etc/pam.d/sshd /etc/pam.d/login)"
if on_server sh -c 'ls /etc/apt/apt.conf.d/*reboot* /usr/local/sbin/*' 2>/dev/null; then fail "it has installed something"; fi

echo "Check mode changes nothing"
run_playbook --check "${alert[@]}" -e linux_baseline_automatic_updates=true -e linux_baseline_automatic_reboot=true
grep -A1 'Change the line for the login alert' "$work/log" | grep -q '^changed' || fail "it doesn't show the change"
[ "$(on_server sha256sum /etc/pam.d/sshd /etc/pam.d/login)" = "$pam" ] || fail "it has changed PAM"
if on_server sh -c 'ls /etc/apt/apt.conf.d/*reboot* /usr/local/sbin/*' 2>/dev/null; then fail "it has installed something"; fi

# Not 5 minutes, or this would take too long
on_server mkdir -p /etc/systemd/system/bumsible-undo.timer.d
docker exec -i "$name" sh -c 'cat >/etc/systemd/system/bumsible-undo.timer.d/test.conf' <<-EOF
	[Timer]
	OnActiveSec=
	OnActiveSec=25s
EOF
broken="session required pam_exec.so /bin/false bumsible-login-alert"
hanging="session required pam_exec.so /usr/bin/tail -f /dev/null bumsible-login-alert"

echo "PAM refuses every new login: the run fails, and the old file comes back at once"
# With its own ControlPath, a new login could use the open connection and always work
ANSIBLE_SSH_ARGS="-o ControlMaster=auto -o ControlPersist=60s -o ControlPath=$work/%C" playbook_refuses 'failed: .*The old files are back' "${alert[@]}" -e "{host_security_login_alert_pam_line: '$broken'}"
[ "$(on_server sha256sum /etc/pam.d/sshd /etc/pam.d/login)" = "$pam" ] || fail "PAM is still changed"
timer_is_off
log_in true || fail "no login is possible"

echo "Every new login hangs, and the run is interrupted: the server goes back by itself"
interrupt_run_when logins_hang "${alert[@]}" -e "{host_security_login_alert_pam_line: '$hanging'}"
if log_in true 5; then fail "the login should hang"; fi
wait_for 40 file_has_not /etc/pam.d/sshd 'tail -f'
wait_for 10 timer_is_done
[ "$(on_server sha256sum /etc/pam.d/sshd /etc/pam.d/login)" = "$pam" ] || fail "PAM is still changed"
timer_is_off
log_in true || fail "no login is possible"

echo "The same, and the server restarts before the time is over"
interrupt_run_when logins_hang "${alert[@]}" -e "{host_security_login_alert_pam_line: '$hanging'}"
docker restart "$name" >/dev/null
on_server grep -q 'tail -f' /etc/pam.d/sshd || fail "the restart came too late for this test"
wait_for 60 file_has_not /etc/pam.d/sshd 'tail -f'
wait_for 10 timer_is_done
timer_is_off
log_in true || fail "no login is possible"

echo "The next run comes before the time is over: it goes back first, and the timer undoes nothing of it"
on_server sh -ec 'bumsible-undo copy /etc/pam.d/sshd
	echo "# unfinished" >>/var/lib/bumsible-new/etc/pam.d/sshd
	bumsible-undo change /etc/pam.d/sshd
	grep unfinished /etc/pam.d/sshd' >/dev/null
run_playbook "${alert[@]}" -vvv --diff
if on_server grep -q unfinished /etc/pam.d/sshd; then fail "the unfinished change is still there"; fi
timer_is_off
sleep 27
on_server grep -q '^session optional pam_exec.so' /etc/pam.d/sshd || fail "the timer has undone a finished run"
if grep -q /secret "$work/log"; then fail "Ansible shows the addresses: $(grep -m1 /secret "$work/log")"; fi
[ "$(on_server stat -c '%U %a' /etc/bumsible-login-alert.conf)" = "root 600" ] || fail "others can read the addresses"

echo "A second run changes nothing"
run_playbook "${alert[@]}"
grep -Eq 'changed=0 ' "$work/log" || fail "$(grep -B1 -A3 '^changed' "$work/log")"

echo "A login calls the addresses one after the other, but sudo does not"
sleep 2
before="$(alerts | wc -l)"
log_in "sudo true && sudo true"
sleep 2
new="$(alerts | tail -n "+$((before + 1))")"
laptop_ip="$(on_laptop hostname -I | tr -d ' ')"
text="SSH login on $(on_server uname -n): admin from $laptop_ip at 20..-..-.. ..:.. UTC"
[ "$(wc -l <<<"$new")" = 2 ] || fail "not one call per address: $new"
head -1 <<<"$new" | grep -Eqx "/secret/fail $text" || fail "wrong first call: $new"
tail -1 <<<"$new" | grep -Eqx "/secret $text" || fail "wrong second call: $new"

echo "A login works without the script, and if it fails or hangs"
# shellcheck disable=SC2016
for script in 'exit 1' 'sleep 600' 'kill -9 $PPID'; do
	docker exec -i "$name" sh -c 'cat >/usr/local/sbin/bumsible-login-alert' <<<$'#!/bin/sh\n'"$script"
	log_in true 10 || fail "no login is possible with: $script"
done
on_server rm /usr/local/sbin/bumsible-login-alert
log_in true 5 || fail "no login is possible without the script"

echo "A login doesn't wait for an address that never answers"
run_playbook -e "{host_security_login_alert_urls: ['http://192.0.2.1/']}"
log_in true 3 || fail "the login waits for the address"

echo "Without addresses, the alert is removed"
run_playbook
[ "$(on_server sha256sum /etc/pam.d/sshd /etc/pam.d/login)" = "$pam" ] || fail "PAM is still changed"
if on_server sh -c 'ls /etc/bumsible-login-alert.conf /usr/local/sbin/bumsible-login-alert' 2>/dev/null; then
	fail "the script or the addresses are still there"
fi

echo "Without systemd, the server couldn't go back: nothing is changed"
on_laptop sh -c 'useradd -m debian && echo "debian ALL=(ALL) NOPASSWD:ALL" >/etc/sudoers.d/debian && mkdir -p ~debian/.ssh /run/sshd &&
	cat >~debian/.ssh/authorized_keys && chown -R debian: ~debian/.ssh && /usr/sbin/sshd' <"$work/ssh.pub"
playbook_refuses 'needs a server with systemd' "${alert[@]}" -e ansible_host=127.0.0.1 -e ansible_user=debian \
	-e ansible_ssh_common_args=-oUserKnownHostsFile=/dev/null
if on_laptop grep -q bumsible /etc/pam.d/sshd; then fail "it has changed PAM"; fi

echo "Old SSH keys: they are only removed with a list of real keys"
exclusive=(-e host_security_ssh_public_keys_exclusive=true)
keys=/home/admin/.ssh/authorized_keys
ssh-keygen -q -t ed25519 -N '' -C lost@laptop -f "$work/lost"
ssh-keygen -q -t ed25519 -N '' -C typo -f "$work/other"
docker exec -i "$name" sh -c "cat >>$keys" <"$work/lost.pub"
docker exec -i "$name" sh -c "sed 's/lost/older/' >${keys}2 && chown admin: ${keys}2 && mkdir -p /root/.ssh && cp ${keys}2 /root/.ssh/authorized_keys" <"$work/other.pub"
key_files() {
	on_server sha256sum "$keys" "${keys}2" /root/.ssh/authorized_keys
}
before="$(key_files)"
playbook_refuses 'needs at least one key' "${exclusive[@]}" -e host_security_allow_password_auth=true -e '{host_security_ssh_public_keys: [""]}'
playbook_refuses 'instead of addresses or files' "${exclusive[@]}" -e '{host_security_ssh_public_keys: ["https://example.com/keys"]}'
[ "$(key_files)" = "$before" ] || fail "it has changed the keys"

echo "Check mode shows the keys that would be removed"
run_playbook --check "${exclusive[@]}"
grep -q "$keys: ssh-ed25519 lost@laptop" "$work/log" || fail "it doesn't show which key it removes"
[ "$(key_files)" = "$before" ] || fail "it has changed the keys"

echo "The key in use is missing in the list: the run fails, and the old keys come back at once"
wrong=("${exclusive[@]}" -e "{host_security_ssh_public_keys: ['$(cat "$work/other.pub")']}")
playbook_refuses 'failed: .*Permission denied.*The old files are back' "${wrong[@]}"
timer_is_off
log_in true || fail "the key in use doesn't work anymore"
log_in true 20 "$work/lost" || fail "the other old key is not back"

echo "The same, and the run ends before it can check the login: the old keys come back by themselves"
cat >"$work/bin-ssh" <<-EOF
	#!/bin/bash
	case "\$*" in *ControlPath=none*) exec -a "$work/ssh" sleep 600 ;; esac
	exec ssh "\$@"
EOF
chmod +x "$work/bin-ssh"
own_key_is_gone() {
	file_has_not "$keys" owner@laptop
}
ANSIBLE_SSH_EXECUTABLE="$work/bin-ssh" interrupt_run_when own_key_is_gone "${wrong[@]}"
if log_in true; then fail "the test is wrong, the key should not work now"; fi
wait_for 40 file_has "$keys" owner@laptop
wait_for 10 timer_is_done
timer_is_off
log_in true || fail "the key in use doesn't work anymore"

echo "Another user logs in from now on, but the check would not use it: nothing changes"
docker exec -i "$name" sh -c 'useradd -m ops && mkdir ~ops/.ssh && cat >~ops/.ssh/authorized_keys && chown -R ops: ~ops/.ssh' <"$work/lost.pub"
playbook_refuses 'Set ansible_user in the inventory.*The old files are back' "${exclusive[@]}" -e ansible_user=admin \
	-e host_security_login_user=ops
on_server grep -q lost@laptop /home/ops/.ssh/authorized_keys || fail "it has removed the key"

echo "With a complete list, the old keys stop working, but those of root stay"
root="$(on_server sha256sum /root/.ssh/authorized_keys)"
run_playbook "${exclusive[@]}"
grep -q "$keys: ssh-ed25519 lost@laptop" "$work/log" || fail "it doesn't show which key it removes"
if log_in true 20 "$work/lost" || log_in true 20 "$work/other"; then fail "an old key still works"; fi
log_in true || fail "the key in use doesn't work anymore"
[ "$(on_server stat -c '%U %a' "$keys")" = "admin 600" ] || fail "wrong owner or mode"
[ "$(on_server sha256sum /root/.ssh/authorized_keys)" = "$root" ] || fail "it has changed the keys of root"
timer_is_off
run_playbook "${exclusive[@]}"
grep -Eq 'changed=0 ' "$work/log" || fail "$(grep -B1 -A3 '^changed' "$work/log")"

echo "Restart after updates: a wrong time is refused"
reboot=(-e linux_baseline_automatic_updates=true -e linux_baseline_automatic_reboot=true)
for time in '"4:30"' 14:30 '"24:00"' now; do
	playbook_refuses 'a time such as .*04:00' "${reboot[@]}" -e "{linux_baseline_automatic_reboot_time: $time}"
done
playbook_refuses 'needs linux_baseline_automatic_updates=true' -e linux_baseline_automatic_reboot=true

echo "It restarts at this time, but only if an update needs it and nobody is logged in"
run_playbook "${reboot[@]}" -e '{linux_baseline_automatic_reboot_time: "04:30"}'
run_playbook "${reboot[@]}" -e '{linux_baseline_automatic_reboot_time: "04:30"}'
grep -Eq 'changed=0 ' "$work/log" || fail "$(grep -B1 -A3 '^changed' "$work/log")"
pkill -f "$work/ssh" # the connection of Ansible, which counts as a login
wait_for 10 nobody_is_logged_in
updates() {
	on_server unattended-upgrade -v 2>&1
}
if updates | grep -i reboot; then fail "it restarts without a reason"; fi
on_server touch /run/reboot-required
log_in 'sleep 60' 70 2>/dev/null &
wait_for 10 somebody_is_logged_in
updates | grep -q 'not rebooting because' || fail "it restarts although somebody is logged in"
pkill -f "$work/ssh"
wait_for 10 nobody_is_logged_in
updates | grep -q 'Reboot scheduled for .* 04:30:00' || fail "it doesn't restart"
on_server shutdown -c

echo "Without the option, it doesn't restart anymore"
run_playbook -e linux_baseline_automatic_updates=true
if on_server sh -c 'ls /etc/apt/apt.conf.d/*reboot*' 2>/dev/null; then fail "it still restarts"; fi
echo "OK"
