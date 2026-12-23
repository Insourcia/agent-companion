#!/bin/zsh
# Construit, assemble, signe et installe « Agent Companion.app » (spec §12).
#   scripts/build-app.sh            → ~/Applications/Agent Companion.app
#   AGT_INSTALL_DIR=… scripts/build-app.sh
#   AGT_SIGN=adhoc scripts/build-app.sh   force la signature ad hoc
#   AGT_SIGN=certificat scripts/build-app.sh  exige le certificat local, sans repli ad hoc (paquet publié)
#   AGT_RELEASE=1 scripts/build-app.sh    paquet publié : clé publique EdDSA, donc mises à jour par Sparkle (écart 97)
#   AGT_NO_INSTALL=1 scripts/build-app.sh  s'arrête au paquet signé de build/ (scripts/package-release.sh)
#   AGT_ARCHS="arm64 x86_64" scripts/build-app.sh  binaire universel (par défaut : l'architecture de cette machine)
#   AGT_JOBS=3 scripts/build-app.sh       limite les tâches de compilation (`swift build -j`), quand la machine est
#                                         chargée ou qu'une autre compilation tourne
#   AGT_INSTALL_ANY=1 scripts/build-app.sh  installe même une révision qui ne contient pas origin/main
set -eu
cd "${0:A:h}/.."
ROOT=$PWD

# N'installer qu'une révision qui contient origin/main. Le 24/11, deux sessions ont installé tour à tour des branches
# différentes au même endroit : l'une, partie de main avant cinq fusions, les a retirées de l'app (remise à zéro du
# graphe des quotas, correctif iTerm, salles sans limite) sans que rien ne le signale. Vérifié avant de compiler, pour
# ne pas perdre un build ; la construction seule (AGT_NO_INSTALL) n'est pas concernée.
if [[ -z ${AGT_NO_INSTALL:-} && -z ${AGT_INSTALL_ANY:-} ]] && git rev-parse -q --verify origin/main >/dev/null 2>&1; then
  GIT_TERMINAL_PROMPT=0 git fetch -q origin main 2>/dev/null \
    || echo "  ! origin/main non rafraîchi (réseau ou identifiants) : comparaison avec la copie locale" >&2
  if ! git merge-base --is-ancestor origin/main HEAD; then
    HERE=$(git branch --show-current); HERE=${HERE:-$(git rev-parse --short HEAD)}
    echo "✗ $HERE ne contient pas origin/main." >&2
    echo "  L'installer retirerait de l'app ce que main a reçu depuis :" >&2
    git log --first-parent --format='    %h %s' HEAD..origin/main | head -12 >&2
    echo "  Intègre main (git merge origin/main), construis sans installer (AGT_NO_INSTALL=1), ou force (AGT_INSTALL_ANY=1)." >&2
    exit 1
  fi
fi
source scripts/versions.env
NAME="Agent Companion"
CERT="Agent Companion Local Signing"
SPARKLE=.build/artifacts/sparkle/Sparkle
SPARKLE_KEY_ACCOUNT=agent-companion   # compte de la clé EdDSA dans le trousseau, comme dans package-release.sh
INSTALL_DIR=${AGT_INSTALL_DIR:-$HOME/Applications}
OUT=build/"$NAME.app"
VERSION=$(sed -n 's/.*static let version = "\(.*\)".*/\1/p' Sources/AgtCore/Paths.swift)
BUILD=$(git rev-list --count HEAD 2>/dev/null || echo 1)
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' Resources/bundle/Info.plist)

# Paquet publié : la clé EdDSA se vérifie avant de compiler, pas après six compilations. Sur un clone neuf, les
# outils de Sparkle n'arrivent qu'avec la première compilation : la vérification attend alors l'assemblage.
# Sans clé, l'outil écrit son erreur sur la sortie standard : seul son code de sortie dit si la clé existe.
sparkle_pubkey() {
  local k
  k=$("$SPARKLE/bin/generate_keys" --account "$SPARKLE_KEY_ACCOUNT" -p 2>/dev/null) && [[ -n $k ]] || return 1
  print -r -- "$k"
}
no_sparkle_key() {
  echo "✗ pas de clé EdDSA « $SPARKLE_KEY_ACCOUNT » dans le trousseau : voir docs/releasing.md" >&2
  exit 1
}
if [[ -n ${AGT_RELEASE:-} && -x $SPARKLE/bin/generate_keys ]]; then
  sparkle_pubkey >/dev/null || no_sparkle_key
fi

# Une compilation par architecture (--triple marche sans Xcode), puis `lipo` en un binaire par produit.
ARCHS=(${=AGT_ARCHS:-$(uname -m)})
BIN=build/bin
[[ -e $BIN ]] && trash "$BIN"
mkdir -p "$BIN"
JOBS=(${AGT_JOBS:+-j} ${AGT_JOBS:-})
for p in agcod agco AgtApp; do
  slices=()
  for a in $ARCHS; do
    echo "› swift build -c release $JOBS --triple $a-apple-macosx14.0 --product $p"
    swift build -c release $JOBS --triple "$a-apple-macosx14.0" --product "$p"
    slices+=(".build/$a-apple-macosx/release/$p")
  done
  lipo -create "${slices[@]}" -output "$BIN/$p"
done
echo "› architectures : $(lipo -archs "$BIN/agco")"

# Nœud pair à pair (Go, module node/, binaire agco-node) : même jeu d'architectures, version de l'app. agcod le lance
# depuis Contents/Helpers. CGO_ENABLED=0 : un binaire statique, sans Xcode.
command -v go >/dev/null || { echo "✗ go absent : il compile le nœud pair à pair (brew install go)" >&2; exit 1; }
slices=()
for a in $ARCHS; do
  goarch=$a; [[ $a == x86_64 ]] && goarch=amd64
  echo "› go build agco-node ($goarch)"
  (cd node && CGO_ENABLED=0 GOOS=darwin GOARCH=$goarch go build -trimpath \
    -ldflags "-s -w -X agentcompanion/node/internal/version.Node=$VERSION" -o "$ROOT/$BIN/agco-node-$goarch" ./cmd/agco-node)
  slices+=("$BIN/agco-node-$goarch")
done
lipo -create "${slices[@]}" -output "$BIN/agco-node"
trash "${slices[@]}"

echo "› assemblage de $OUT"
[[ -e "$OUT" ]] && trash "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Helpers" "$OUT/Contents/Library/LaunchAgents" "$OUT/Contents/Resources" \
  "$OUT/Contents/Frameworks"
cp "$BIN/AgtApp" "$OUT/Contents/MacOS/AgentCompanion"
cp "$BIN/agcod" "$BIN/agco" "$BIN/agco-node" "$OUT/Contents/Helpers/"
# Sparkle (mises à jour) : le framework universel de l'artefact SwiftPM, sans ses services XPC, qui ne servent qu'aux
# apps sous bac à sable. L'exécutable le cherche dans Contents/Frameworks.
rsync -a --exclude XPCServices "$SPARKLE/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$OUT/Contents/Frameworks/"
otool -l "$OUT/Contents/MacOS/AgentCompanion" | grep -q '@executable_path/../Frameworks' \
  || install_name_tool -add_rpath @executable_path/../Frameworks "$OUT/Contents/MacOS/AgentCompanion"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" Resources/bundle/Info.plist > "$OUT/Contents/Info.plist"
if [[ -n ${AGT_RELEASE:-} ]]; then
  # Paquet publié : clé publique EdDSA, recherche quotidienne sans question au deuxième lancement, paquet vérifié avant
  # d'être décompressé, flux signé. Une copie construite pour ce Mac n'a pas de clé : Sparkle n'y démarre pas.
  PUBKEY=$(sparkle_pubkey) || no_sparkle_key
  for kv in "SUPublicEDKey string $PUBKEY" "SUEnableAutomaticChecks bool true" \
            "SUVerifyUpdateBeforeExtraction bool true" "SURequireSignedFeed bool true"; do
    /usr/libexec/PlistBuddy -c "Add :$kv" "$OUT/Contents/Info.plist"
  done
  # Flux public (releases GitHub, posé par package-release.sh) : l'app le lit à la place de celui de l'espace d'équipe.
  if [[ -n ${AGT_FLUX_PUBLIC:-} ]]; then
    [[ $AGT_FLUX_PUBLIC == https://* ]] || { echo "✗ AGT_FLUX_PUBLIC : https attendu ($AGT_FLUX_PUBLIC)" >&2; exit 1; }
    /usr/libexec/PlistBuddy -c "Add :SUFeedURL string $AGT_FLUX_PUBLIC" "$OUT/Contents/Info.plist"
  fi
fi
cp "Resources/bundle/$BUNDLE_ID.daemon.plist" "$OUT/Contents/Library/LaunchAgents/"
cp -R Resources/bundle/fr.lproj Resources/bundle/en.lproj "$OUT/Contents/Resources/"
# Help skill copied by the daemon into the followed Claude Code profiles (UserHelpSkill).
cp -R Resources/bundle/skills "$OUT/Contents/Resources/"
cp Resources/bundle/AppIcon.icns "$OUT/Contents/Resources/"   # fabriqué par scripts/make-icon.sh
# Licences de ce qui est compilé ou embarqué dans le paquet (docs/dependencies.md).
LIC="$OUT/Contents/Resources/Licenses"
mkdir -p "$LIC"
# install -m 0644 : les copies de SwiftPM sont en lecture seule, ce qui ferait échouer le
# `xattr -dr com.apple.quarantine` du README sur l'app téléchargée.
install -m 0644 THIRD_PARTY_NOTICES.md "$LIC/"
install -m 0644 .build/checkouts/GRDB.swift/LICENSE "$LIC/GRDB.swift-LICENSE"
install -m 0644 .build/checkouts/swift-argument-parser/LICENSE.txt "$LIC/swift-argument-parser-LICENSE.txt"
install -m 0644 "$SPARKLE/LICENSE" "$LIC/Sparkle-LICENSE"
# Licences des modules Go compilés dans le nœud (libp2p et ses dépendances) : un module sans licence arrête le build.
(cd node && go list -deps -f '{{with .Module}}{{if not .Main}}{{.Path}}|{{.Dir}}{{end}}{{end}}' ./cmd/agco-node) | sort -u |
  while IFS='|' read -r mod dir; do
    f=$(ls "$dir" 2>/dev/null | grep -iE '^(LICEN[CS]E|COPYING)' | head -1)
    [[ -n $f ]] || { echo "✗ licence introuvable pour le module Go $mod" >&2; exit 1; }
    install -m 0644 "$dir/$f" "$LIC/go-${mod//\//_}-LICENSE"
  done
# Binaires NATS (jalon 5) : copiés seulement s'ils ont été téléchargés dans build/vendor/, et jamais sans leur licence.
for b in nats nats-server; do
  if [[ -x build/vendor/$b ]]; then
    if [[ ! -f build/vendor/LICENSE-$b ]]; then
      echo "✗ licence de $b absente de build/vendor : relancer scripts/fetch-nats.sh" >&2; exit 1
    fi
    for a in $ARCHS; do
      lipo -archs build/vendor/$b | tr ' ' '\n' | grep -qx "$a" \
        || { echo "✗ build/vendor/$b sans $a : relancer AGT_ARCHS=\"$ARCHS\" scripts/fetch-nats.sh" >&2; exit 1; }
    done
    cp build/vendor/$b "$OUT/Contents/Helpers/"
    install -m 0644 build/vendor/LICENSE-$b "$LIC/$b-LICENSE"
  fi
done

# Choix de l'identité : certificat local si codesign peut s'en servir sans fenêtre d'autorisation,
# sinon signature ad hoc.
sign_with_timeout() {
  local id=$1; shift
  codesign --force --options runtime --timestamp=none --sign "$id" "$@" &
  local pid=$!
  ( sleep 20; kill $pid 2>/dev/null ) &
  local watchdog=$!
  if wait $pid; then kill $watchdog 2>/dev/null || true; return 0; fi
  kill $watchdog 2>/dev/null || true
  return 1
}
IDENTITY="-"
if [[ ${AGT_SIGN:-} != adhoc ]] && security find-certificate -c "$CERT" >/dev/null 2>&1; then
  PROBE=$(mktemp -d)/probe; cp "$OUT/Contents/Helpers/agco" "$PROBE"
  if sign_with_timeout "$CERT" "$PROBE" 2>/dev/null; then
    IDENTITY=$CERT
  else
    echo "  ! codesign n'a pas pu utiliser « $CERT » sans autorisation : repli ad hoc" >&2
  fi
  trash "${PROBE:h}" 2>/dev/null || true
fi
if [[ ${AGT_SIGN:-} == certificat && $IDENTITY == - ]]; then
  # Un paquet publié signé ad hoc change d'identité à chaque version : macOS redemanderait les autorisations
  # (iTerm, trousseau) à chaque mise à jour.
  echo "✗ un paquet publié se signe avec « $CERT » : voir docs/releasing.md (scripts/make-cert.sh)" >&2
  exit 1
fi
echo "› signature : ${IDENTITY/-/ad hoc}"
# Du plus profond au plus haut.
for f in "$OUT"/Contents/Helpers/*; do
  base=${f:t}
  codesign --force --options runtime --timestamp=none --entitlements Resources/bundle/AgentCompanion.entitlements --sign "$IDENTITY" \
    --identifier "$BUNDLE_ID.$base" "$f"
done
FW="$OUT/Contents/Frameworks/Sparkle.framework"
for f in "$FW/Versions/B/Autoupdate" "$FW/Versions/B/Updater.app" "$FW"; do
  codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$f"
done
# L'exécutable principal charge Sparkle : ses droits à lui permettent de charger un framework sans Team ID.
codesign --force --options runtime --timestamp=none --entitlements Resources/bundle/AgentCompanion-app.entitlements --sign "$IDENTITY" "$OUT"
codesign --verify --deep --strict "$OUT"
if [[ -n ${AGT_NO_INSTALL:-} ]]; then
  # Forgotten by LaunchServices: `brew upgrade` reopens the app by its identifier, and macOS could pick this copy
  # instead of the installed one (2026-12-22).
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -u "$PWD/$OUT" >/dev/null 2>&1 || true
  echo "✓ $OUT ($VERSION, build $BUILD, signature ${IDENTITY/-/ad hoc}), non installé"; exit 0
fi

echo "› installation dans $INSTALL_DIR"
mkdir -p "$INSTALL_DIR"
DEST="$INSTALL_DIR/$NAME.app"
# Arrête le démon de l'ancienne copie avant de la remplacer : un processus encore attaché au paquet mis
# à la corbeille fait échouer le lancement suivant.
launchctl bootout "gui/$(id -u)/$BUNDLE_ID.daemon" 2>/dev/null || true
for i in {1..20}; do pgrep -f "$NAME.app/Contents/Helpers/agcod" >/dev/null || break; sleep 0.5; done
# L'app ouverte aussi : laissée en marche, elle tournerait depuis la corbeille, et son bouton « Relancer le démon »
# y rattacherait le démon (launchd ne le trouve plus dès que la copie est oubliée). Rouverte à la fin.
APP_WAS_RUNNING=
APP_PIDS=($(pgrep -f "$DEST/Contents/MacOS/AgentCompanion" || true))
if (( ${#APP_PIDS} )); then
  APP_WAS_RUNNING=1
  # Fermeture normale (comme ⌘Q) par le numéro de processus, quel que soit l'identifiant que porte la copie ouverte.
  # JXA appelle une méthode sans argument dès qu'on la nomme : `.terminate`, sans parenthèses.
  for pid in $APP_PIDS; do
    osascript -l JavaScript -e "ObjC.import('AppKit'); \$.NSRunningApplication.runningApplicationWithProcessIdentifier($pid).terminate" \
      >/dev/null 2>&1 || true
  done
  for i in {1..20}; do pgrep -f "$DEST/Contents/MacOS/AgentCompanion" >/dev/null || break; sleep 0.5; done
  pkill -TERM -f "$DEST/Contents/MacOS/AgentCompanion" 2>/dev/null || true
fi
if [[ -e "$DEST" ]]; then trash "$DEST"; fi
ditto "$OUT" "$DEST"
echo "✓ $DEST ($VERSION, build $BUILD, signature ${IDENTITY/-/ad hoc})"
# LaunchServices garde la trace des copies précédentes (dossier build/, corbeille) : launchd peut alors
# résoudre le paquet vers une copie dont la signature ne correspond plus (OS_REASON_CODESIGNING).
LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSR" -u "$OUT" >/dev/null 2>&1 || true
for old in "$HOME"/.Trash/"$NAME"*.app(N); do "$LSR" -u "$old" >/dev/null 2>&1 || true; done
"$LSR" -f "$DEST" >/dev/null 2>&1 || true
# Réenregistre le démon : la contrainte de lancement de launchd suit la signature du binaire.
# Juste après l'installation, BTM peut encore viser l'ancien paquet : on vérifie que le démon répond, sinon on recommence.
# Le premier lancement d'un binaire signé ad hoc peut échouer pendant ~1 min (évaluation de la nouvelle
# signature) : on réessaie toutes les 12 s pendant 2 min.
# Un démon lancé depuis la nouvelle copie mais muet est en train de démarrer : avant une migration du schéma, il
# copie toute la base (300 Mo, plusieurs minutes sur un Mac chargé). Le réenregistrer le tuerait et la copie
# repartirait de zéro (vécu le 2026-11-25 avec la v21 : dix relances) : on l'attend, 20 min au plus.
DAEMON_OK=
DAEMON_BUSY=
for attempt in {1..10}; do
  "$DEST/Contents/MacOS/AgentCompanion" --reregister-daemon >/dev/null || true
  for i in {1..12}; do
    sleep 1
    if "$DEST/Contents/Helpers/agco" daemon status >/dev/null 2>&1; then
      echo "› démon actif (essai $attempt)"; DAEMON_OK=1; break 2
    fi
  done
  pid=$(launchctl print "gui/$(id -u)/$BUNDLE_ID.daemon" 2>/dev/null | awk '$1 == "pid" { print $3; exit }')
  [[ -n $pid && "$(ps -o comm= -p "$pid" 2>/dev/null)" == "$DEST/Contents/Helpers/agcod" ]] || continue
  echo "› démon lancé (pid $pid) mais pas encore à l'écoute : il migre sans doute la base, attente sans relance"
  for i in {1..240}; do
    sleep 5
    if "$DEST/Contents/Helpers/agco" daemon status >/dev/null 2>&1; then
      echo "› démon actif après $(( 12 + i * 5 )) s"; DAEMON_OK=1; break 2
    fi
    kill -0 "$pid" 2>/dev/null || continue 2
  done
  DAEMON_BUSY=$pid; break
done
if [[ -n $APP_WAS_RUNNING ]]; then open "$DEST" && echo "› app rouverte"; fi
[[ -n $DAEMON_OK ]] && exit 0
if [[ -n $DAEMON_BUSY ]]; then
  echo "  ! le démon (pid $DAEMON_BUSY) tourne mais ne répond toujours pas après 20 min : voir agcod.log, sans le relancer" >&2
else
  echo "  ! le démon ne répond pas après 10 réenregistrements : voir launchctl print gui/$(id -u)/$BUNDLE_ID.daemon" >&2
fi
exit 1
