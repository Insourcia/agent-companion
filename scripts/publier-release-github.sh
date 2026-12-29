#!/bin/zsh
# Publie sur GitHub ce que package-release.sh a préparé dans build/release/github/ (AGT_GITHUB_RELEASES ou
# AGT_GITHUB_DEPOT posé) :
#   scripts/publier-release-github.sh                       release v<version> avec le zip, sa somme et appcast.xml
#   AGT_NOTES=notes.md scripts/publier-release-github.sh    mêmes notes que celles du flux, en texte de la release
# puis met à jour Casks/agent-companion.rb dans le tap Homebrew (AGT_HOMEBREW_TAP, défaut <organisation>/homebrew-tap)
# s'il existe. Les Mac lisent le flux de la dernière release : publier, c'est donc annoncer la version à tous.
# Une release existante n'est jamais remplacée : un paquet refait prend un nouveau numéro de version.
# Les fichiers partent un par un dans un brouillon, publié une fois complet : un envoi coupé se reprend en
# relançant le script, et aucun Mac ne voit une release à moitié envoyée.
# Le dépôt doit être public pour que les Mac et Homebrew lisent ses releases sans compte GitHub.
set -eu
cd "${0:A:h}/.."
source scripts/publication-env.sh
DEPOT=${AGT_GITHUB_RELEASES:-${AGT_GITHUB_DEPOT:-}}
[[ -n $DEPOT ]] || { echo "✗ AGT_GITHUB_RELEASES et AGT_GITHUB_DEPOT absents (voir scripts/publication-env.sh)" >&2; exit 1; }
source scripts/github-compte.sh
TAP=${AGT_HOMEBREW_TAP:-${DEPOT%%/*}/homebrew-tap}
GH=build/release/github
zips=($GH/Agent-Companion-*.zip(N))
(( ${#zips} == 1 )) || { echo "✗ $GH : un seul Agent-Companion-<version>.zip attendu, lancer package-release.sh avec AGT_GITHUB_DEPOT" >&2; exit 1; }
ZIP=${zips[1]}
VERSION=${${ZIP:t:r}#Agent-Companion-}
TAG=v$VERSION
for f in "$ZIP.sha256" "$GH/appcast.xml" "$GH/agent-companion.rb"; do
  [[ -f $f ]] || { echo "✗ $f absent : relancer package-release.sh" >&2; exit 1; }
done
grep -q "github.com/$DEPOT/releases/download/$TAG/" "$GH/appcast.xml" \
  || { echo "✗ appcast.xml ne cite pas les releases de $DEPOT ($TAG) : relancer package-release.sh" >&2; exit 1; }
(cd $GH && shasum -a 256 -c "${ZIP:t}.sha256" >/dev/null) || { echo "✗ somme SHA-256 du zip incorrecte" >&2; exit 1; }
STATE=$(gh release view "$TAG" --repo "$DEPOT" --json isDraft --jq .isDraft 2>/dev/null || true)
if [[ $STATE == false ]]; then
  echo "✗ la release $TAG existe déjà sur $DEPOT : changer AgtIdentity.version" >&2; exit 1
fi

notes=(--notes "")
[[ -n ${AGT_NOTES:-} ]] && { [[ -f $AGT_NOTES ]] || { echo "✗ notes introuvables : $AGT_NOTES" >&2; exit 1; }; notes=(--notes-file "$AGT_NOTES") }

# retry <command…>: a slow or cut connection makes GitHub drop the upload (HTTP 408) or the TLS handshake time out.
retry() {
  local n
  for n in 1 2 3 4 5; do
    "$@" && return 0
    (( n < 5 )) && { echo "· essai $n sans succès, reprise dans $((n * 10)) s" >&2; sleep $((n * 10)); }
  done
  return 1
}
if [[ $STATE == true ]]; then echo "· brouillon $TAG déjà présent : envoi repris"
else retry gh release create "$TAG" --repo "$DEPOT" --draft --title "Agent Companion $VERSION" "${notes[@]}"; fi
for f in "$ZIP" "$ZIP.sha256" "$GH/appcast.xml"; do
  sum=sha256:$(shasum -a 256 "$f" | cut -d' ' -f1)
  sent=$(gh release view "$TAG" --repo "$DEPOT" --json assets --jq ".assets[] | select(.name == \"${f:t}\" and .state == \"uploaded\") | .digest" 2>/dev/null || true)
  [[ $sent == $sum ]] && { echo "· ${f:t} déjà envoyé"; continue; }
  retry gh release upload "$TAG" "$f" --repo "$DEPOT" --clobber \
    || { echo "✗ ${f:t} non envoyé : relancer ce script, le brouillon $TAG est gardé" >&2; exit 1; }
done
retry gh release edit "$TAG" --repo "$DEPOT" --draft=false --latest "${notes[@]}" >/dev/null

# Contrôle : ce que la release sert est bien ce qui a été construit.
CHECK=$(mktemp -d)
gh release download "$TAG" --repo "$DEPOT" --dir "$CHECK" --pattern '*.sha256' --pattern 'appcast.xml'
cmp -s "$CHECK/appcast.xml" "$GH/appcast.xml" || { echo "✗ appcast.xml de la release différent du fichier local" >&2; exit 1; }
cmp -s "$CHECK/${ZIP:t}.sha256" "$ZIP.sha256" || { echo "✗ somme de la release différente de la somme locale" >&2; exit 1; }
trash "$CHECK"
FLUXF=$(mktemp)
FLUX=${AGT_FLUX_PUBLIC:-https://github.com/$DEPOT/releases/latest/download/appcast.xml}
if curl -fsSL -o "$FLUXF" "$FLUX" && cmp -s "$FLUXF" "$GH/appcast.xml"; then
  echo "✓ $FLUX répond sans compte et sert le flux de $TAG"
else
  echo "· $FLUX ne sert pas le flux de $TAG sans compte (dépôt privé, redirection absente ?) : les Mac n'y trouveront pas cette version"
fi
trash "$FLUXF"

if gh repo view "$TAP" >/dev/null 2>&1; then
  CHEMIN=Casks/agent-companion.rb
  args=(-X PUT "repos/$TAP/contents/$CHEMIN" -f "message=agent-companion $VERSION" -f "content=$(base64 < "$GH/agent-companion.rb" | tr -d '\n')")
  if SHA=$(gh api "repos/$TAP/contents/$CHEMIN" --jq .sha 2>/dev/null); then args+=(-f "sha=$SHA"); fi
  gh api "${args[@]}" >/dev/null
  NOM=${(L)${TAP%%/*}}/${${TAP#*/}#homebrew-}/agent-companion
  echo "✓ $TAP : $CHEMIN passe à $VERSION (brew trust --cask $NOM puis brew install --cask $NOM)"
else
  echo "· tap $TAP introuvable : cask non publié ($GH/agent-companion.rb)"
fi
echo "✓ release $TAG publiée sur $DEPOT"
