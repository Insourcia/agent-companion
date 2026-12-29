#!/bin/bash
# Bascule §13 : remplace les anciens utilitaires de ~/.local/bin par le client fin clients/agco-legacy.
# Les originaux (fichiers ou liens) sont gardés une fois dans ~/.local/bin/.avant-agt/.
#   scripts/install-clients.sh            installe (ou met à jour) les clients fins
#   scripts/install-clients.sh --restore  remet les originaux
set -euo pipefail
BIN="$HOME/.local/bin"
KEEP="$BIN/.avant-agt"
SRC="$(cd "$(dirname "$0")/.." && pwd)/clients/agco-legacy"
NAMES=(ccs ccsleep ccwake ccrestore ccmove cc-tabs-snapshot bus-go)

if [ "${1:-}" = "--restore" ]; then
  for n in "${NAMES[@]}"; do
    if [ -e "$KEEP/$n" ] || [ -L "$KEEP/$n" ]; then
      [ -e "$BIN/$n" ] && trash "$BIN/$n"
      mv "$KEEP/$n" "$BIN/$n"
      echo "rétabli : $n"
    fi
  done
  exit 0
fi

mkdir -p "$KEEP"
for n in "${NAMES[@]}"; do
  if { [ -e "$BIN/$n" ] || [ -L "$BIN/$n" ]; } && ! { [ -e "$KEEP/$n" ] || [ -L "$KEEP/$n" ]; }; then
    if grep -q "agco-legacy\|Clients fins des anciens utilitaires" "$BIN/$n" 2>/dev/null; then :; else
      mv "$BIN/$n" "$KEEP/$n"
      echo "gardé : $KEEP/$n"
    fi
  fi
  [ -L "$BIN/$n" ] && trash "$BIN/$n"
  install -m 0755 "$SRC" "$BIN/$n"
  echo "client fin : $BIN/$n"
done
