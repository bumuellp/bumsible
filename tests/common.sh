# Starts a throwaway server and a second container as the laptop. All SSH connections go through the laptop.
# Sourced by the tests, which set $playbook and $options. Needs docker and ansible.
# shellcheck shell=bash disable=SC2034,SC2154

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
image="${IMAGE:-debian:13}"
built="bumsible-test-${image//:/-}"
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

docker build -q -t "$built" - >/dev/null <<-EOF
	FROM $image
	# The roles need most of these. Installing them here saves two minutes per test
	RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends systemd systemd-sysv dbus python3 sudo \
		openssh-server iproute2 iptables wireguard-tools ufw netcat-openbsd libpam-systemd curl gnupg ca-certificates jq \
		nftables unattended-upgrades >/dev/null
	CMD ["/sbin/init"]
EOF
# Its own network, so that the server keeps its address after a reboot
docker network create "$name" >/dev/null
docker run -d --name "$name" --network "$name" --privileged --tmpfs /run --tmpfs /tmp --memory 1g "$built" >/dev/null
docker run -d --name "$laptop" --network "$name" --cap-add NET_ADMIN --memory 256m "$built" sleep infinity >/dev/null
public="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$name")"

ssh-keygen -q -t ed25519 -N '' -C owner@laptop -f "$work/ssh"
# Some providers don't allow a login as root
docker exec -i "$name" sh -c 'useradd -m debian && echo "debian ALL=(ALL) NOPASSWD:ALL" >/etc/sudoers.d/debian &&
	mkdir ~debian/.ssh && cat >~debian/.ssh/authorized_keys && chown -R debian: ~debian/.ssh' <"$work/ssh.pub"

export ANSIBLE_PIPELINING=True                 # much faster
downloaded="$HOME/.cache/bumsible-collections" # kept, because downloading them takes a minute
export ANSIBLE_COLLECTIONS_PATH="$work/collections:$downloaded"
export ANSIBLE_SSH_CONTROL_PATH_DIR="$work/ssh-connections"
export ANSIBLE_SSH_EXTRA_ARGS="-o ProxyCommand='docker exec -i $laptop nc -N %h %p' -o IdentityFile=$work/ssh \
	-o IdentitiesOnly=yes -o UserKnownHostsFile=$work/known-hosts -o StrictHostKeyChecking=accept-new"
{
	ansible-galaxy collection install -r "$here/requirements.yml" -p "$downloaded" &&
		ansible-galaxy collection build "$here/.." --output-path "$work" &&
		ansible-galaxy collection install --no-deps "$work"/*.tar.gz -p "$work/collections"
} >"$work/log" 2>&1 || fail "$(tail -20 "$work/log")"

playbook() {
	exec setsid ansible-playbook "$playbook" -i "$work/inventory" \
		"${options[@]}" "$@" >"$work/log" 2>&1
}

run_playbook() {
	(playbook "$@") || fail "$(tail -40 "$work/log")"
}

# Runs the playbook, which has to fail with this text
playbook_refuses() {
	if (playbook "${@:2}"); then fail "the playbook should have failed: $1"; fi
	tr -s ' \n' ' ' <"$work/log" | grep -q "$1" || fail "it failed for another reason: $(tail -40 "$work/log")"
}
