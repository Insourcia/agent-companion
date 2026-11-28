#!/bin/bash
# Installs or updates the relay on an Ubuntu or Debian machine reachable over SSH
# (account with sudo). Builds the binary on this Mac, uploads it, then runs
# host-setup.sh on the machine. See README.md.
#
#   deploy/relay/install.sh <ssh host> [domain] [expected peer ID]
#   deploy/relay/install.sh ubuntu@relay.agentcompanion.app relay.agentcompanion.app 12D3KooW…
#
# With an expected peer ID, the install stops (and puts the previous service
# back) if the relay comes up with any other identity.
set -euo pipefail
if [ $# -lt 1 ]; then
	sed -n '2,10p' "$0"
	exit 2
fi
HOST=$1
DOMAIN=${2:-}
EXPECTED_ID=${3:-}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
FILES=(agco-relay agco-relay.service host-setup.sh)

case "$(ssh "$HOST" uname -m)" in
x86_64) GOARCH=amd64 ;;
aarch64) GOARCH=arm64 ;;
*) echo "unsupported architecture" >&2; exit 1 ;;
esac
VERSION=$(git -C "$ROOT" describe --always --dirty)
LOCAL=$(mktemp -d)
cleanup() {
	for f in "${FILES[@]}"; do rm -f "$LOCAL/$f"; done
	rmdir "$LOCAL"
}
trap cleanup EXIT

echo "== Build ($GOARCH, $VERSION)"
(cd "$ROOT/server/agco-relay" &&
	CGO_ENABLED=0 GOOS=linux GOARCH=$GOARCH go build -trimpath -ldflags "-s -w -X main.version=$VERSION" -o "$LOCAL/agco-relay" .)
cp "$HERE/agco-relay.service" "$HERE/host-setup.sh" "$LOCAL/"

echo "== Upload"
REMOTE=$(ssh "$HOST" mktemp -d)
scp -q "${FILES[@]/#/$LOCAL/}" "$HOST:$REMOTE/"
# ssh joins its arguments into one command line: quote them so that an empty
# domain still takes its place.
ssh "$HOST" "sudo bash $(printf '%q ' "$REMOTE/host-setup.sh" "$REMOTE" "$DOMAIN" "$EXPECTED_ID")"
