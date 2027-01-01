#!/usr/bin/env bash
# Tests the script that puts old files back, in seconds and without Ansible. Needs docker.
set -euo pipefail

# It runs itself again in a container, because it changes the files for logins
if [ "${1:-}" != --in-container ]; then
	here="$(cd "$(dirname "$0")" && pwd)"
	exec docker run --rm --tmpfs /small:size=64k -v "$here:/tests:ro" \
		-v "$here/../roles/host_security/files/bumsible-undo:/usr/local/sbin/bumsible-undo:ro" \
		debian:13 /tests/bumsible-undo.sh --in-container
fi

fail() {
	echo "FAILED: $*" >&2
	exit 1
}
refuses() {
	if "$@" 2>/dev/null; then fail "it should have failed: $*"; fi
}
# Only remembers whether the timer runs
cat >/usr/local/bin/systemctl <<-'END'
	#!/bin/sh
	case "$1" in restart) touch /timer ;; disable) rm -f /timer ;; esac
END
chmod +x /usr/local/bin/systemctl

useradd -m alice
pam=/etc/pam.d/sshd
keys=/home/alice/.ssh/authorized_keys
start() { # with the old files, and copies that have new text
	rm -rf /var/lib/bumsible-* /timer
	mkdir -p "${keys%/*}"
	echo old >$pam
	echo old >$keys
	chown -R alice: "${keys%/*}"
	chmod 600 $keys
	bumsible-undo copy $pam $keys
	echo new >/var/lib/bumsible-new$pam
	echo new >/var/lib/bumsible-new$keys
}
has() {
	[ "$(cat $pam $keys | sort -u)" = "$1" ] || fail "expected only $1 files: $(head $pam $keys)"
	[ "$(stat -c '%U %a' $pam $keys | xargs)" = "root 644 alice 600" ] || fail "wrong owner or mode"
	[ -z "$(find /etc/pam.d /home/alice/.ssh -name '*.??????')" ] || fail "a temporary file is left"
}
is_done() {
	if [ -e /timer ] || [ -e /var/lib/bumsible-undo.tar ] || [ -e /var/lib/bumsible-new ]; then fail "something is left"; fi
}

echo "Copies change nothing, until they are used"
start
has old
bumsible-undo change $pam $keys
has new
[ -e /timer ] || fail "the timer doesn't run"

echo "Nobody confirms: the old files come back, and it is too late to confirm"
bumsible-undo now
has old
is_done
refuses bumsible-undo never

echo "Confirmed: the new files stay, even if the timer ends at the same moment"
start
bumsible-undo change $pam $keys
bumsible-undo never
bumsible-undo now
has new
is_done

echo "The timer of an older run ends before the change: this one can still be undone"
start
bumsible-undo now
bumsible-undo change $pam $keys
bumsible-undo now
has old

echo "A second change has to wait for the first"
start
bumsible-undo change $pam $keys
bumsible-undo copy $pam $keys
refuses bumsible-undo change $pam $keys
bumsible-undo now
has old

echo "It fails after the first file: both come back"
start
rm /var/lib/bumsible-new$keys
refuses bumsible-undo change $pam $keys
[ "$(cat $pam)" = new ] || fail "the test is wrong, the first file should be new"
[ -e /timer ] || fail "the timer doesn't run"
bumsible-undo now
rm -f "$keys".*
has old

echo "No space to save the old files: nothing changes"
start
ln -s /small/undo.tar.new /var/lib/bumsible-undo.tar.new
head -c 64k /dev/zero >/small/full
refuses bumsible-undo change $pam $keys
has old

echo "A link becomes a file, and its target stays"
start
mv $pam /etc/target
ln -s /etc/target $pam
bumsible-undo copy $pam
echo new >/var/lib/bumsible-new$pam
bumsible-undo change $pam
[ "$(cat $pam /etc/target | xargs)" = "new old" ] || fail "it has changed the target of the link"
bumsible-undo now
[ "$(readlink $pam)" = /etc/target ] || fail "the link is not back"
echo "OK"
