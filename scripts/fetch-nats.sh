#!/bin/zsh
# Télécharge les binaires nats et nats-server épinglés dans scripts/versions.env, vérifie leur somme
# SHA-256 contre le SHA256SUMS de la release, et les pose dans build/vendor/ pour build-app.sh, avec leur licence.
#   scripts/fetch-nats.sh                       → architecture de cette machine
#   AGT_ARCHS="arm64 x86_64" scripts/fetch-nats.sh  → binaires universels (lipo)
set -eu
cd "${0:A:h}/.."
source scripts/versions.env
ARCHS=(${=AGT_ARCHS:-$(uname -m)})
VENDOR=build/vendor
mkdir -p "$VENDOR"

fetch() { # url fichier
  curl -fsSL --retry 2 -o "$2" "$1"
}
check() { # dossier fichier
  local want got
  want=$(awk -v f="$2" '$2==f || $2=="*"f {print $1}' "$1/SHA256SUMS")
  got=$(shasum -a 256 "$1/$2" | awk '{print $1}')
  [[ -n $want && $want == "$got" ]] || { echo "✗ somme SHA-256 incorrecte pour $2" >&2; exit 1; }
}

# Chaque téléchargement dans un dossier neuf et vide (données non fiables).
DL=$(mktemp -d "${TMPDIR:-/tmp}/agco-nats.XXXXXX")
trap 'trash "$DL" 2>/dev/null || true' EXIT

mkdir "$DL/srv" "$DL/cli"
fetch "https://github.com/nats-io/nats-server/releases/download/v$NATS_SERVER_VERSION/SHA256SUMS" "$DL/srv/SHA256SUMS"
fetch "https://github.com/nats-io/natscli/releases/download/v$NATS_CLI_VERSION/SHA256SUMS" "$DL/cli/SHA256SUMS"
srv=(); cli=()
for A in $ARCHS; do
  R=$A; [[ $R == x86_64 ]] && R=amd64
  S=nats-server-v$NATS_SERVER_VERSION-darwin-$R
  fetch "https://github.com/nats-io/nats-server/releases/download/v$NATS_SERVER_VERSION/$S.tar.gz" "$DL/srv/$S.tar.gz"
  check "$DL/srv" "$S.tar.gz"
  mkdir "$DL/srv/$R" && tar -xzf "$DL/srv/$S.tar.gz" -C "$DL/srv/$R"
  srv+=("$DL/srv/$R/$S/nats-server")
  # Licence Apache-2.0 : elle accompagne le binaire dans tout paquet distribué (build-app.sh).
  cp "$DL/srv/$R/$S/LICENSE" "$VENDOR/LICENSE-nats-server"

  C=nats-$NATS_CLI_VERSION-darwin-$R
  fetch "https://github.com/nats-io/natscli/releases/download/v$NATS_CLI_VERSION/$C.zip" "$DL/cli/$C.zip"
  check "$DL/cli" "$C.zip"
  mkdir "$DL/cli/$R" && ditto -x -k "$DL/cli/$C.zip" "$DL/cli/$R"
  cli+=("$DL/cli/$R/$C/nats")
  cp "$DL/cli/$R/$C/LICENSE" "$VENDOR/LICENSE-nats"
done
lipo -create "${srv[@]}" -output "$VENDOR/nats-server"
lipo -create "${cli[@]}" -output "$VENDOR/nats"
chmod +x "$VENDOR/nats" "$VENDOR/nats-server"
echo "✓ $VENDOR/nats $("$VENDOR/nats" --version), $VENDOR/nats-server $("$VENDOR/nats-server" --version) ($(lipo -archs "$VENDOR/nats"))"
