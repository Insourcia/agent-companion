#!/bin/bash
# Captures de démonstration pour le README, sur des données inventées.
#
#   swift build && scripts/demo-screenshots.sh [dossier de sortie]        (défaut : docs/screenshots)
#
# Un démon d'essai tourne dans un faux dossier personnel (`scripts/demo-data.py`) : il ne lit ni les vrais profils
# Claude Code, ni le trousseau, ni le démon installé, et il ne relève aucun quota. Les sessions « vivantes » sont
# des processus qui ne font que tenir de la mémoire, arrêtés à la fin. L'app rend ses vues elle-même
# (`AGT_SNAPSHOT_DIR`), sans autorisation d'enregistrement de l'écran, et n'envoie aucune action au démon. Sa
# fenêtre s'affiche quelques secondes pendant les captures : un pointeur posé dessus laisse une infobulle sur l'image.
#
# Variables :
#   AGT_DEMO_BIN     binaires à utiliser (défaut : .build/debug)
#   AGT_DEMO_SCENES  scènes de `SceneSnapshots`, séparées par des virgules ; `@slug` y est remplacé par
#                    l'identifiant de la session de démonstration
#   AGT_DEMO_THEME   graphite (défaut), braise ou clair
#   AGT_DEMO_LANG    en (défaut) ou fr
#   AGT_DEMO_DIR     dossier de travail, gardé à la fin pour relire les journaux (sinon créé puis mis à la corbeille)
set -euo pipefail
cd "$(dirname "$0")/.."

BIN=${AGT_DEMO_BIN:-.build/debug}
OUT=${1:-docs/screenshots}
THEME=${AGT_DEMO_THEME:-graphite}
LANGUE=${AGT_DEMO_LANG:-en}
SCENES=${AGT_DEMO_SCENES:-sessions:@checkout-address,vue:popover,vue:quotas}
DATA="python3 -I scripts/demo-data.py"

for b in agcod AgtApp; do
  [ -x "$BIN/$b" ] || { echo "✗ $BIN/$b absent : lance d'abord swift build" >&2; exit 1; }
done
BIN=$(cd "$BIN" && pwd)

# Dossier de travail : chemin court (le socket du démon ne tient pas dans plus de 103 octets) et sans lien
# symbolique (sous /tmp, le dossier personnel et les chemins des projets ne se recouperaient plus, et l'app
# n'abrégerait rien en « ~ »).
KEEP=${AGT_DEMO_DIR:+1}
DEMO=${AGT_DEMO_DIR:-$(mktemp -d /Users/Shared/agco-demo.XXXXXX)}
mkdir -p "$DEMO" "$OUT"
FAKE_HOME="$DEMO/alice"
SUPPORT="$FAKE_HOME/Library/Application Support/AgentCompanion"
[ "$(cd "$DEMO" && pwd -P)" = "$DEMO" ] || { echo "✗ $DEMO passe par un lien symbolique : choisis un chemin réel" >&2; exit 1; }
[ ! -e "$FAKE_HOME" ] || { echo "✗ $FAKE_HOME existe déjà : donne un dossier de travail vide" >&2; exit 1; }
[ "$(printf %s "$SUPPORT/daemon.sock" | wc -c)" -le 103 ] || { echo "✗ $DEMO : chemin trop long pour le socket du démon" >&2; exit 1; }

# Tout ce que lancent le démon et l'app voit le faux dossier personnel. AGT_PROFILES écarte la découverte des
# profils par les processus `claude` vivants, qui ramènerait les vrais.
# `exec`, car les appels sont en arrière-plan : `$!` est alors le processus lancé, et non un sous-shell dont la mort
# le laisserait tourner.
demo_env() {
  exec env HOME="$FAKE_HOME" CFFIXED_USER_HOME="$FAKE_HOME" AGT_SUPPORT_DIR="$SUPPORT" \
      AGT_PROFILES="$($DATA profils "$FAKE_HOME")" AGT_QUOTA_DISABLED=1 AGT_LANG="$LANGUE" "$@"
}

PIDS=()
cleanup() {
  for p in "${PIDS[@]:-}"; do [ -z "$p" ] || { kill "$p" && wait "$p"; } 2>/dev/null || true; done
  if [ -n "$KEEP" ]; then echo "· dossier de travail gardé : $DEMO"; else trash "$DEMO"; fi
}
trap cleanup EXIT

# Paquet jetable autour des binaires : les traductions ne se chargent que depuis un paquet `.app`. Son identifiant
# n'est pas celui de l'app installée, dont il ne partage donc ni les réglages ni le démon.
APP="$DEMO/Agent Companion.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"
cp "$BIN/AgtApp" "$APP/Contents/MacOS/AgentCompanion"
cp "$BIN/agcod" "$APP/Contents/Helpers/"
# Un binaire de SwiftPM cherche Sparkle à côté de lui.
[ ! -d "$BIN/Sparkle.framework" ] || ln -s "$BIN/Sparkle.framework" "$APP/Contents/MacOS/Sparkle.framework"
cp -R Resources/bundle/fr.lproj Resources/bundle/en.lproj "$APP/Contents/Resources/"
# L'icône : le récap de la semaine la reprend dans son image.
cp Resources/bundle/AppIcon.icns "$APP/Contents/Resources/"
VERSION=$(sed -n 's/.*static let version = "\(.*\)".*/\1/p' Sources/AgtCore/Paths.swift)
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/0/" Resources/bundle/Info.plist > "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier app.agentcompanion.demo" "$APP/Contents/Info.plist"

$DATA home "$FAKE_HOME"

# Une session vivante = un processus qui tient la mémoire annoncée, dix minutes au plus.
LIVE=()
while read -r mo; do
  python3 -I -c 'import sys, time
b = bytearray(int(sys.argv[1]) << 20)
b[::4096] = b"\x01" * len(b[::4096])
time.sleep(600)' "$mo" &
  LIVE+=($!); PIDS+=($!)
done < <($DATA vivantes)
$DATA registre "$FAKE_HOME" "${LIVE[@]}"

demo_env "$APP/Contents/Helpers/agcod" >"$DEMO/agcod.out" 2>&1 &
PIDS+=($!)

# Le démon ingère les transcripts au démarrage ; la base se garnit ensuite.
for i in $(seq 1 90); do
  if $DATA base "$FAKE_HOME" 2>"$DEMO/base.err"; then break; fi
  [ "$i" -lt 90 ] || { echo "✗ ingestion non terminée après 90 s : $(cat "$DEMO/base.err")" >&2; exit 1; }
  sleep 1
done

SHOTS="$DEMO/captures"
RESOLVED=$SCENES
for slug in $(printf %s "$SCENES" | grep -oE '@[a-z0-9-]+' | sort -u); do
  RESOLVED=${RESOLVED//$slug/$($DATA id "${slug#@}")}
done
[ "$LANGUE" = fr ] && REGION=fr_FR || REGION=en_US
demo_env AGT_SNAPSHOT_DIR="$SHOTS" AGT_SNAPSHOT_SCENES="$RESOLVED" "$APP/Contents/MacOS/AgentCompanion" \
  -onboardingDone YES -theme "$THEME" -AppleLanguages "($LANGUE)" -AppleLocale "$REGION" >"$DEMO/app.out" 2>&1 &
APP_PID=$!; PIDS+=($APP_PID)
# L'app quitte d'elle-même après la dernière scène ; au-delà de trois minutes, elle est arrêtée.
for i in $(seq 1 180); do kill -0 "$APP_PID" 2>/dev/null || break; sleep 1; done
if kill "$APP_PID" 2>/dev/null; then echo "✗ l'app n'a pas fini ses captures en 3 min" >&2; fi

ls "$SHOTS"/*.png >/dev/null 2>&1 || { echo "✗ aucune capture produite, voir $DEMO/app.out (relance avec AGT_DEMO_DIR pour le garder)" >&2; exit 1; }
[ "$THEME" = graphite ] && SUFFIX= || SUFFIX="-$THEME"
for f in "$SHOTS"/*.png; do
  # Nom de la scène sans l'identifiant de session : « sessions », « popover ». Une fenêtre réelle porte en plus son rang.
  name=$(basename "$f" .png | sed -E 's/-[0-9a-f]{8}-[0-9a-f-]{27}//')
  case "$name" in vue-*) name=${name#vue-}; offscreen=1 ;; *) name=$(printf %s "$name" | sed -E 's/-[0-9]+$//'); offscreen= ;; esac
  dest="$OUT/$name$SUFFIX.png"
  cp "$f" "$dest"
  # Une vue rendue hors écran l'est dans une fenêtre plus haute qu'elle. Les quotas s'arrêtent après l'activité
  # par jour : la page entière ferait une image de deux écrans.
  if [ -n "$offscreen" ]; then
    case "$name" in quotas*) $DATA rogner "$dest" 2300 >/dev/null ;; *) $DATA rogner "$dest" >/dev/null ;; esac
  fi
  echo "✓ $dest"
done
