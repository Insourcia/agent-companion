#!/bin/bash
# Prepares the relay machine and installs the uploaded version. Run as root by
# install.sh, on Ubuntu or Debian. Idempotent: it runs again on every update.
#
#   host-setup.sh <upload directory> [domain] [expected peer ID]
#
# A machine still running the previous install (service agco-relais, files with
# French names) is migrated: settings and identity key are copied under the new
# names, the new service is started, and the old files are moved aside to
# /root/agco-relais.retired-<date>, never deleted. If the new service does not
# come up with the same peer ID, the old one is put back.
set -euo pipefail
UPLOAD=$1
DOMAIN=${2:-}
EXPECTED_ID=${3:-}
export DEBIAN_FRONTEND=noninteractive

SERVICE=agco-relay.service
BIN=/usr/local/bin/agco-relay
UNIT=/etc/systemd/system/$SERVICE
CONF=/etc/agco-relay
# DynamicUser: systemd keeps the state in /var/lib/private/<name> and links
# /var/lib/<name> to it. At each start it hands the directory, recursively, to
# the service's dynamic account.
STATE=/var/lib/private/agco-relay
KEY=$STATE/identity.key

# Previous install, before the English rename.
OLD_SERVICE=agco-relais.service
OLD_BIN=/usr/local/bin/agco-relais
OLD_UNIT=/etc/systemd/system/$OLD_SERVICE
OLD_CONF=/etc/agco-relais
OLD_STATE=/var/lib/private/agco-relais
OLD_KEY=$OLD_STATE/identite.key
RETIRED=/root/agco-relais.retired-$(date +%Y%m%d-%H%M%S)

step() { printf '\n== %s\n' "$*"; }
die() {
	echo "ERROR: $*" >&2
	exit 1
}

# retire moves a path aside under $RETIRED, keeping its full path, instead of
# deleting it.
retire() {
	local p=$1
	[ -e "$p" ] || [ -L "$p" ] || return 0
	install -d -m 0700 "$RETIRED"
	mkdir -p "$RETIRED$(dirname "$p")"
	mv "$p" "$RETIRED$p"
	echo "moved aside: $p -> $RETIRED$p"
}

MIGRATE=0
if [ -f "$OLD_UNIT" ] || [ -d "$OLD_CONF" ] || [ -d "$OLD_STATE" ]; then
	MIGRATE=1
fi

step "Packages: automatic security updates, persistent firewall"
apt-get -qq update
apt-get -qq -y install unattended-upgrades iptables-persistent >/dev/null
# Reboot at night when a kernel update requires it.
cat >/etc/apt/apt.conf.d/52agco-relay <<'EOF'
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "04:30";
EOF
retire /etc/apt/apt.conf.d/52agco-relais
systemctl enable --now unattended-upgrades.service >/dev/null

step "SSH: keys only, no root, no tunnels"
cat >/etc/ssh/sshd_config.d/10-agco-relay.conf <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
X11Forwarding no
AllowTcpForwarding no
AllowAgentForwarding no
MaxAuthTries 3
EOF
if sshd -t; then
	retire /etc/ssh/sshd_config.d/10-agco-relais.conf
	systemctl reload ssh 2>/dev/null || systemctl reload sshd
else
	echo "SSH configuration rejected by sshd -t: removed" >&2
	rm -f /etc/ssh/sshd_config.d/10-agco-relay.conf
fi

step "Network: UDP buffers for QUIC"
cat >/etc/sysctl.d/60-agco-relay.conf <<'EOF'
net.core.rmem_max = 7500000
net.core.wmem_max = 7500000
EOF
retire /etc/sysctl.d/60-agco-relais.conf
sysctl -q --system

step "Firewall, IPv4 and IPv6: SSH, 443 and 4001 (TCP and UDP), nothing else"
base() { # $1 = iptables | ip6tables
	local t=$1
	# A machine without a reject rule (bare Debian) gets a base policy. The
	# hosting provider's (Oracle: final REJECT in INPUT) keeps its own.
	if "$t" -S INPUT | grep -qE -- '-j (REJECT|DROP)( |$)|^-P INPUT DROP'; then
		return
	fi
	"$t" -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
	"$t" -A INPUT -i lo -j ACCEPT
	if [ "$t" = iptables ]; then
		"$t" -A INPUT -p icmp -j ACCEPT
		"$t" -A INPUT -p udp --sport 67 --dport 68 -j ACCEPT
	else
		"$t" -A INPUT -p ipv6-icmp -j ACCEPT
		"$t" -A INPUT -p udp --sport 547 --dport 546 -j ACCEPT
	fi
	"$t" -A INPUT -p tcp --dport 22 -j ACCEPT
	"$t" -A INPUT -j DROP
}
relay_chain() {
	local t=$1
	"$t" -N AGCO-RELAY 2>/dev/null || "$t" -F AGCO-RELAY
	"$t" -A AGCO-RELAY -p tcp -m multiport --dports 443,4001 -j ACCEPT
	"$t" -A AGCO-RELAY -p udp -m multiport --dports 443,4001 -j ACCEPT
	"$t" -C INPUT -j AGCO-RELAY 2>/dev/null || "$t" -I INPUT 1 -j AGCO-RELAY
	# The previous install's chain holds the same rules: it goes once the new
	# one is in place, so the ports never close.
	while "$t" -D INPUT -j AGCO-RELAIS 2>/dev/null; do :; done
	if "$t" -n -L AGCO-RELAIS >/dev/null 2>&1; then
		"$t" -F AGCO-RELAIS
		"$t" -X AGCO-RELAIS
	fi
}
for t in iptables ip6tables; do
	base "$t"
	relay_chain "$t"
done
netfilter-persistent save >/dev/null

step "Relay: binary, service, settings"
install -m 0755 "$UPLOAD/agco-relay" "$BIN"
install -m 0644 "$UPLOAD/agco-relay.service" "$UNIT"
install -d -m 0755 "$CONF"

# Settings of the previous install, under the new names. The options in the
# environment file are renamed flag by flag.
if [ ! -f "$CONF/allowlist.txt" ] && [ -f "$OLD_CONF/autorises.txt" ]; then
	sed -e 's|^# Machines admises sur ce relais privé : un identifiant de pair par ligne\.$|# Machines allowed on this private relay: one peer ID per line.|' \
		-e 's|^# Après modification : systemctl reload agco-relais (relue seule en 30 s sinon)\.$|# After editing: systemctl reload agco-relay (otherwise reread within 30 s).|' \
		-e 's|agco-relais|agco-relay|g' \
		"$OLD_CONF/autorises.txt" >"$CONF/allowlist.txt"
	chmod 0644 "$CONF/allowlist.txt"
	echo "allowlist copied from $OLD_CONF/autorises.txt"
fi
if [ ! -f "$CONF/relay.env" ] && [ -f "$OLD_CONF/relais.env" ]; then
	sed -E -e 's#/etc/agco-relais/autorises\.txt#/etc/agco-relay/allowlist.txt#g' \
		-e 's#/etc/agco-relais/#/etc/agco-relay/#g' \
		-e 's#/var/lib/(private/)?agco-relais#/var/lib/\1agco-relay#g' \
		-e 's/\bAGCO_RELAIS_OPTIONS\b/AGCO_RELAY_OPTIONS/g' \
		-e 's/--autorises\b/--allowlist/g' \
		-e 's/--domaine\b/--domain/g' \
		-e 's/--ecoute\b/--listen/g' \
		-e 's/--annonce\b/--announce/g' \
		-e 's/--donnees\b/--data/g' \
		-e 's/--duree-circuit\b/--circuit-duration/g' \
		-e 's/--volume-circuit\b/--circuit-data/g' \
		-e 's/--memoire\b/--memory/g' \
		-e 's/--descripteurs\b/--file-descriptors/g' \
		-e 's/--bilan\b/--stats-interval/g' \
		"$OLD_CONF/relais.env" >"$CONF/relay.env"
	chmod 0644 "$CONF/relay.env"
	if grep -qE -- 'agco-relais|AGCO_RELAIS|--(autorises|domaine|ecoute|annonce|donnees|duree-circuit|volume-circuit|memoire|descripteurs|bilan)\b' "$CONF/relay.env"; then
		die "$CONF/relay.env still holds an old name after translation, fix it by hand (old service untouched)"
	fi
	echo "options translated from $OLD_CONF/relais.env: $(cat "$CONF/relay.env")"
fi

if [ ! -f "$CONF/allowlist.txt" ]; then
	printf '# Machines allowed on this private relay: one peer ID per line.\n# After editing: systemctl reload agco-relay (otherwise reread within 30 s).\n' \
		>"$CONF/allowlist.txt"
	chmod 0644 "$CONF/allowlist.txt"
fi
options="--allowlist $CONF/allowlist.txt"
[ -n "$DOMAIN" ] && options="--domain $DOMAIN $options"
if [ ! -f "$CONF/relay.env" ]; then
	printf 'AGCO_RELAY_OPTIONS="%s"\n' "$options" >"$CONF/relay.env"
	chmod 0644 "$CONF/relay.env"
fi

# Identity: the peer ID is built into every app, it must survive the migration.
OLD_ID=""
if [ -f "$OLD_KEY" ]; then
	OLD_ID=$("$BIN" id --key "$OLD_KEY") || die "cannot read $OLD_KEY (old service untouched)"
	echo "peer ID of the previous install: $OLD_ID"
	if [ -n "$EXPECTED_ID" ] && [ "$OLD_ID" != "$EXPECTED_ID" ]; then
		die "$OLD_KEY gives $OLD_ID, not the expected $EXPECTED_ID (old service untouched)"
	fi
fi
WANT_ID=${EXPECTED_ID:-$OLD_ID}
if [ -f "$OLD_KEY" ] && [ ! -f "$KEY" ]; then
	# Placed before the first start, owned by root: systemd hands the directory
	# to the new dynamic account when the service starts.
	install -d -m 0700 "$STATE"
	install -m 0600 "$OLD_KEY" "$KEY"
	if [ -d "$OLD_STATE/acme" ] && [ ! -e "$STATE/acme" ]; then
		cp -a "$OLD_STATE/acme" "$STATE/acme" # certificate cache: no new Let's Encrypt request
	fi
	echo "identity key copied to $KEY (the original stays in place)"
fi
if [ -f "$KEY" ]; then
	KEY_ID=$("$BIN" id --key "$KEY") || die "cannot read $KEY"
	if [ -n "$WANT_ID" ] && [ "$KEY_ID" != "$WANT_ID" ]; then
		die "$KEY gives $KEY_ID, not $WANT_ID (old service untouched)"
	fi
fi

running_id() { # peer ID logged by the service since $START, empty if none yet
	journalctl -u "$SERVICE" --since "$START" --no-pager -o cat 2>/dev/null |
		sed -n 's/^relay \(12D3[1-9A-HJ-NP-Za-km-z]*\)$/\1/p' | tail -n 1
}
fail() {
	echo "ERROR: $*" >&2
	journalctl -u "$SERVICE" --since "$START" -n 30 --no-pager -o cat >&2 || true
	if [ "$MIGRATE" = 1 ] && [ -f "$OLD_UNIT" ]; then
		systemctl disable --now "$SERVICE" || true
		systemctl enable --now "$OLD_SERVICE" && echo "previous service $OLD_SERVICE started again" >&2
	else
		systemctl stop "$SERVICE" || true
		echo "$SERVICE stopped" >&2
	fi
	exit 1
}

systemctl daemon-reload
if [ -f "$OLD_UNIT" ]; then
	step "Migration: stopping $OLD_SERVICE"
	systemctl disable --now "$OLD_SERVICE"
fi
systemctl enable "$SERVICE" >/dev/null
START=$(date '+%Y-%m-%d %H:%M:%S')
sleep 1
systemctl restart "$SERVICE" || fail "$SERVICE did not start"

RUNNING_ID=""
for _ in $(seq 30); do
	RUNNING_ID=$(running_id)
	[ -n "$RUNNING_ID" ] && break
	sleep 1
done
sleep 2
systemctl is-active --quiet "$SERVICE" || fail "$SERVICE is not running"
[ -n "$RUNNING_ID" ] || fail "$SERVICE logged no peer ID within 30 s"
if [ -n "$WANT_ID" ] && [ "$RUNNING_ID" != "$WANT_ID" ]; then
	fail "$SERVICE runs as $RUNNING_ID, expected $WANT_ID"
fi
echo "peer ID: $RUNNING_ID${WANT_ID:+ (as expected)}"

if [ "$MIGRATE" = 1 ]; then
	step "Migration: moving the previous install aside"
	retire "$OLD_UNIT"
	retire "$OLD_CONF"
	retire "$OLD_STATE"
	retire /var/lib/agco-relais
	retire "$OLD_BIN"
	systemctl daemon-reload
	systemctl reset-failed "$OLD_SERVICE" 2>/dev/null || true
	echo "kept in $RETIRED, old identity key included. Delete it once the relay is confirmed."
fi

step "Status"
echo "version: $("$BIN" version)"
echo "options: $(cat "$CONF/relay.env")"
echo "machines allowed: $(grep -cvE '^\s*(#|$)' "$CONF/allowlist.txt" || true)"
journalctl -u "$SERVICE" -n 20 --no-pager -o cat
ss -lntup | grep agco-relay || true
for f in agco-relay agco-relay.service host-setup.sh; do rm -f "$UPLOAD/$f"; done
rmdir "$UPLOAD" 2>/dev/null || true
