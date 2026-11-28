#!/bin/bash
# Prépare la machine du relais et installe la version envoyée. Lancé en root par
# installer.sh, sur Ubuntu ou Debian. Idempotent : se relance à chaque mise à jour.
#
#   machine.sh <dossier des fichiers envoyés> [domaine]
set -euo pipefail
ENVOI=$1
DOMAINE=${2:-}
export DEBIAN_FRONTEND=noninteractive

etape() { printf '\n== %s\n' "$*"; }

etape "Paquets : mises à jour de sécurité automatiques, pare-feu persistant"
apt-get -qq update
apt-get -qq -y install unattended-upgrades iptables-persistent >/dev/null
# Redémarrage la nuit quand une mise à jour du noyau l'exige.
cat > /etc/apt/apt.conf.d/52agco-relais <<'EOF'
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "04:30";
EOF
systemctl enable --now unattended-upgrades.service >/dev/null

etape "SSH : clés seulement, pas de root, pas de tunnel"
cat > /etc/ssh/sshd_config.d/10-agco-relais.conf <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
X11Forwarding no
AllowTcpForwarding no
AllowAgentForwarding no
MaxAuthTries 3
EOF
if sshd -t; then
	systemctl reload ssh 2>/dev/null || systemctl reload sshd
else
	echo "configuration SSH refusée par sshd -t : retirée" >&2
	rm -f /etc/ssh/sshd_config.d/10-agco-relais.conf
fi

etape "Réseau : tampons UDP pour QUIC"
cat > /etc/sysctl.d/60-agco-relais.conf <<'EOF'
net.core.rmem_max = 7500000
net.core.wmem_max = 7500000
EOF
sysctl -q --system

etape "Pare-feu, IPv4 et IPv6 : SSH, 443 et 4001 (TCP et UDP), rien d'autre"
socle() { # $1 = iptables | ip6tables
	local t=$1
	# Une machine sans règle de rejet (Debian nue) reçoit un socle. Celle de l'hébergeur
	# (Oracle : REJECT final dans INPUT) garde le sien.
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
relais() {
	local t=$1
	"$t" -N AGCO-RELAIS 2>/dev/null || "$t" -F AGCO-RELAIS
	"$t" -A AGCO-RELAIS -p tcp -m multiport --dports 443,4001 -j ACCEPT
	"$t" -A AGCO-RELAIS -p udp -m multiport --dports 443,4001 -j ACCEPT
	"$t" -C INPUT -j AGCO-RELAIS 2>/dev/null || "$t" -I INPUT 1 -j AGCO-RELAIS
}
for t in iptables ip6tables; do
	socle "$t"
	relais "$t"
done
netfilter-persistent save >/dev/null

etape "Relais : binaire, service, réglages"
install -m 0755 "$ENVOI/agco-relais" /usr/local/bin/agco-relais
install -m 0644 "$ENVOI/agco-relais.service" /etc/systemd/system/agco-relais.service
install -d -m 0755 /etc/agco-relais
if [ ! -f /etc/agco-relais/autorises.txt ]; then
	printf '# Machines admises sur ce relais privé : un identifiant de pair par ligne.\n# Après modification : systemctl reload agco-relais (relue seule en 30 s sinon).\n' \
		> /etc/agco-relais/autorises.txt
	chmod 0644 /etc/agco-relais/autorises.txt
fi
options="--autorises /etc/agco-relais/autorises.txt"
[ -n "$DOMAINE" ] && options="--domaine $DOMAINE $options"
if [ ! -f /etc/agco-relais/relais.env ]; then
	printf 'AGCO_RELAIS_OPTIONS="%s"\n' "$options" > /etc/agco-relais/relais.env
	chmod 0644 /etc/agco-relais/relais.env
fi
systemctl daemon-reload
systemctl enable agco-relais.service >/dev/null
systemctl restart agco-relais.service
sleep 2
systemctl is-active agco-relais.service

etape "État"
echo "version : $(/usr/local/bin/agco-relais version)"
echo "options : $(cat /etc/agco-relais/relais.env)"
echo "machines admises : $(grep -cvE '^\s*(#|$)' /etc/agco-relais/autorises.txt || true)"
journalctl -u agco-relais -n 20 --no-pager -o cat
ss -lntup | grep agco-relais || true
rm -rf "$ENVOI"
