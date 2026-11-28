#!/bin/bash
# Installe ou met à jour le relais sur une machine Ubuntu ou Debian joignable en SSH
# (compte avec sudo). Construit le binaire sur ce Mac, l'envoie, puis lance
# machine.sh sur la machine. Voir README.md.
#
#   deploy/relais/installer.sh <hôte ssh> [domaine]
#   deploy/relais/installer.sh ubuntu@relay.agentcompanion.app relay.agentcompanion.app
set -euo pipefail
if [ $# -lt 1 ]; then
	sed -n '2,7p' "$0"
	exit 2
fi
HOTE=$1
DOMAINE=${2:-}
ICI=$(cd "$(dirname "$0")" && pwd)
RACINE=$(cd "$ICI/../.." && pwd)

case "$(ssh "$HOTE" uname -m)" in
x86_64) GOARCH=amd64 ;;
aarch64) GOARCH=arm64 ;;
*) echo "architecture non prise en charge" >&2; exit 1 ;;
esac
VERSION=$(git -C "$RACINE" describe --always --dirty)
LOCAL=$(mktemp -d)
trap 'rm -rf "$LOCAL"' EXIT

echo "== Construction ($GOARCH, $VERSION)"
(cd "$RACINE/server/agco-relais" &&
	CGO_ENABLED=0 GOOS=linux GOARCH=$GOARCH go build -trimpath -ldflags "-s -w -X main.version=$VERSION" -o "$LOCAL/agco-relais" .)
cp "$ICI/agco-relais.service" "$ICI/machine.sh" "$LOCAL/"

echo "== Envoi"
DISTANT=$(ssh "$HOTE" mktemp -d)
scp -q "$LOCAL/agco-relais" "$LOCAL/agco-relais.service" "$LOCAL/machine.sh" "$HOTE:$DISTANT/"
ssh "$HOTE" sudo bash "$DISTANT/machine.sh" "$DISTANT" "$DOMAINE"
