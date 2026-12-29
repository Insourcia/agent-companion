#!/bin/zsh
# Paquet à distribuer : l'app signée par le certificat local, compressée en zip, sans rien installer sur cette machine,
# et le flux Sparkle qui l'annonce (écart 97).
#   scripts/package-release.sh   → build/release/Agent-Companion-<version>.zip (Apple Silicon et Intel), sa somme SHA-256,
#                                  et build/release/mises-a-jour/ (paquets publiés et appcast.xml)
#   AGT_NOTES=notes.md scripts/package-release.sh   avec des notes de version (Markdown), montrées par la fenêtre de
#                                  mise à jour
#   scripts/publier-mise-a-jour.sh  les envoie ensuite au serveur de l'espace d'équipe.
# Le flux cite l'adresse où les paquets seront servis : AGT_MAJ_URL, lue dans l'environnement ou dans
# ~/.config/agent-companion/publication.env (scripts/publication-env.sh). Sans elle, le zip est construit, pas le flux.
# Avec AGT_GITHUB_RELEASES ou AGT_GITHUB_DEPOT (organisation/nom), le paquet lit son flux sur la dernière release de
# ce dépôt (ou sur AGT_FLUX_PUBLIC, qui y redirige), et
# build/release/github/ reçoit ce qu'il faut y joindre : le zip, appcast.xml, et le cask Homebrew du tap
# (scripts/publier-release-github.sh les publie).
# Signature par le certificat local, jamais ad hoc : elle ne change pas d'une version à l'autre, donc macOS garde les
# autorisations (iTerm, trousseau) d'une mise à jour à l'autre. Le certificat n'a pas à être reconnu sur l'autre Mac :
# macOS et Sparkle comparent son empreinte (exigence désignée `certificate leaf = H"…"`), pas sa chaîne de confiance.
# Sans Developer ID ni notarisation, Gatekeeper bloque l'app téléchargée à la première installation : le README dit
# comment l'ouvrir. Les mises à jour suivantes passent par Sparkle, qui retire l'attribut de quarantaine.
set -eu
cd "${0:A:h}/.."
SPARKLE=.build/artifacts/sparkle/Sparkle
SPARKLE_KEY_ACCOUNT=agent-companion   # compte de la clé EdDSA dans le trousseau, comme dans build-app.sh
source scripts/publication-env.sh
MAJ_URL=${AGT_MAJ_URL:-}
DEPOT=${AGT_GITHUB_RELEASES:-${AGT_GITHUB_DEPOT:-}}
if [[ -n $DEPOT ]]; then
  [[ $DEPOT =~ '^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$' ]] || { echo "✗ dépôt des releases : organisation/nom attendu ($DEPOT)" >&2; exit 1; }
  # « latest » suit la dernière release publiée, hors brouillons et préversions.
  export AGT_FLUX_PUBLIC=${AGT_FLUX_PUBLIC:-https://github.com/$DEPOT/releases/latest/download/appcast.xml}
fi
if [[ -n $(git status --porcelain --untracked-files=no) ]]; then
  echo "✗ fichiers suivis modifiés : committer d'abord, pour que le paquet corresponde à un commit" >&2; exit 1
fi
export AGT_ARCHS="arm64 x86_64"
for f in nats nats-server LICENSE-nats LICENSE-nats-server; do
  [[ -e build/vendor/$f ]] || { scripts/fetch-nats.sh; break; }
done
[[ $(lipo -archs build/vendor/nats) == *x86_64* && $(lipo -archs build/vendor/nats) == *arm64* ]] || scripts/fetch-nats.sh
AGT_SIGN=certificat AGT_RELEASE=1 AGT_NO_INSTALL=1 scripts/build-app.sh
APP="build/Agent Companion.app"
VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")
BUILD=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$APP/Contents/Info.plist")
mkdir -p build/release
ZIP=build/release/Agent-Companion-$VERSION.zip
[[ -e $ZIP ]] && trash "$ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
(cd build/release && shasum -a 256 "${ZIP:t}" > "${ZIP:t}.sha256")
echo "✓ $ZIP ($(du -h "$ZIP" | cut -f1)), build $BUILD, commit $(git rev-parse --short HEAD)"
cat "$ZIP.sha256"
if [[ -n $DEPOT ]]; then
  # Release GitHub : un seul zip, celui des premières installations, que le flux et Homebrew citent aussi. Une release
  # ne se refait pas sous le même tag (publier-release-github.sh refuse), donc le nom n'a pas besoin du build. Le flux
  # n'annonce que cette version : le dossier repart de zéro, et Sparkle ne lit que la plus récente.
  GH=build/release/github
  TAG=v$VERSION
  [[ -e $GH ]] && trash "$GH"
  mkdir -p "$GH"
  cp -c "$ZIP" "$GH/${ZIP:t}"
  cp "$ZIP.sha256" "$GH/"
  if [[ -n ${AGT_NOTES:-} ]]; then
    [[ -f $AGT_NOTES ]] || { echo "✗ notes de version introuvables : $AGT_NOTES" >&2; exit 1; }
    cp "$AGT_NOTES" "$GH/${ZIP:t:r}.md"
  fi
  "$SPARKLE/bin/generate_appcast" --account "$SPARKLE_KEY_ACCOUNT" \
    --download-url-prefix "https://github.com/$DEPOT/releases/download/$TAG/" \
    --maximum-deltas 0 --embed-release-notes "$GH"
  grep -q "releases/download/$TAG/${ZIP:t}" "$GH/appcast.xml" || { echo "✗ $GH/appcast.xml ne cite pas $TAG/${ZIP:t}" >&2; exit 1; }
  grep -q 'sparkle:edSignature' "$GH/appcast.xml" || { echo "✗ $GH/appcast.xml : paquet non signé" >&2; exit 1; }
  [[ -e $GH/${ZIP:t:r}.md ]] && trash "$GH/${ZIP:t:r}.md"
  # Cask du tap Homebrew (<organisation>/homebrew-tap, Casks/agent-companion.rb). L'app n'est ni signée par un
  # Developer ID ni notarisée : sans le retrait de la quarantaine, Gatekeeper refuserait de l'ouvrir. Sparkle la met
  # ensuite à jour lui-même (auto_updates), Homebrew ne la remplace pas.
  SHA=$(shasum -a 256 "$GH/${ZIP:t}" | cut -d' ' -f1)
  cat > "$GH/agent-companion.rb" <<RUBY
cask "agent-companion" do
  version "$VERSION"
  sha256 "$SHA"

  url "https://github.com/$DEPOT/releases/download/v#{version}/Agent-Companion-#{version}.zip"
  name "Agent Companion"
  desc "Companion app for running many Claude Code sessions across several accounts"
  homepage "https://github.com/$DEPOT"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on macos: :sonoma

  app "Agent Companion.app"
  binary "#{appdir}/Agent Companion.app/Contents/Helpers/agco"

  postflight_steps do
    run "/usr/bin/xattr",
        args:           ["-dr", "com.apple.quarantine", "{{appdir}}/Agent Companion.app"],
        writable_paths: ["{{appdir}}/Agent Companion.app"]
  end

  uninstall launchctl: "app.agentcompanion.daemon",
            quit:      "app.agentcompanion"

  zap trash: [
    "~/Library/Application Support/AgentCompanion",
    "~/Library/Preferences/app.agentcompanion.plist",
  ]
end
RUBY
  echo "✓ $GH : ${ZIP:t}, appcast.xml (flux lu par l'app : $AGT_FLUX_PUBLIC) et agent-companion.rb"
  echo "  scripts/publier-release-github.sh pour créer la release $TAG et mettre le cask à jour"
fi
if [[ -z $MAJ_URL ]]; then
  echo "· flux de l'espace d'équipe non construit : AGT_MAJ_URL absent (voir scripts/publication-env.sh)"
  exit 0
fi
# Flux : un paquet par build publié dans build/release/mises-a-jour/, dont generate_appcast refait le flux (sans
# paquets différentiels), signé par la clé EdDSA du trousseau. Sparkle n'installe qu'un paquet signé par cette clé.
# Le numéro de build est dans le nom : un paquet refait pour la même version ne remplace jamais, sous la même adresse,
# un fichier qu'un Mac est peut-être en train de télécharger.
MAJ=build/release/mises-a-jour
PAQUET=Agent-Companion-$VERSION-$BUILD
mkdir -p "$MAJ"
for f in "$MAJ/$PAQUET.zip" "$MAJ/$PAQUET.md"; do [[ -e $f ]] && trash "$f"; done
cp "$ZIP" "$MAJ/$PAQUET.zip"
if [[ -n ${AGT_NOTES:-} ]]; then
  [[ -f $AGT_NOTES ]] || { echo "✗ notes de version introuvables : $AGT_NOTES" >&2; exit 1; }
  cp "$AGT_NOTES" "$MAJ/$PAQUET.md"
fi
"$SPARKLE/bin/generate_appcast" --account "$SPARKLE_KEY_ACCOUNT" --download-url-prefix "$MAJ_URL" \
  --maximum-deltas 0 --embed-release-notes "$MAJ"
grep -q "$PAQUET.zip" "$MAJ/appcast.xml" || { echo "✗ appcast.xml ne cite pas $PAQUET.zip" >&2; exit 1; }
echo "✓ $MAJ/appcast.xml annonce $VERSION (build $BUILD) : scripts/publier-mise-a-jour.sh pour l'envoyer"
