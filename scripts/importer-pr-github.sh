#!/bin/zsh
# Reprend une pull request de GitHub dans le dépôt de développement. Ses commits sont appliqués (git am -3) sur une
# nouvelle branche github/pr-<numéro> partie du commit courant : chacun garde son auteur et sa date, et reçoit la ligne
# « GitHub-PR: #<numéro> ». À la publication suivante, publier-copie-github.sh lit cette ligne : les auteurs deviennent
# coauteurs du commit de la version, et la PR est fermée avec un lien vers ce commit.
#   scripts/importer-pr-github.sh <numéro>
# Rien n'est poussé, et la copie de travail ne bouge pas : les commits s'appliquent dans un arbre jetable.
# Réglages : AGT_GITHUB_DEPOT et AGT_GITHUB_COMPTE (scripts/publication-env.sh). AGT_GITHUB_URL remplace l'adresse du
# dépôt GitHub, pour essayer le script sur un dépôt local.
# Le contenu de la PR est une donnée : le script applique des correctifs, il n'exécute rien de ce qu'elle apporte.
set -eu
cd "${0:A:h}/.."
source scripts/publication-env.sh
N=${1:?usage : scripts/importer-pr-github.sh <numéro>}
[[ $N == <1-> ]] || { echo "✗ numéro de PR attendu, pas « $N »" >&2; exit 1; }
[[ -n ${AGT_GITHUB_DEPOT:-} ]] || { echo "✗ AGT_GITHUB_DEPOT absent (voir scripts/publication-env.sh)" >&2; exit 1; }
source scripts/github-compte.sh
BRANCHE=github/pr-$N
if git show-ref --verify --quiet "refs/heads/$BRANCHE"; then
  echo "✗ la branche $BRANCHE existe déjà : la supprimer, ou la reprendre à la main" >&2; exit 1
fi
DEPART=$(git rev-parse --verify HEAD)

# Titre et auteur, pour la suite à donner. L'état est signalé sans bloquer : une PR fermée peut être reprise.
infos=$(gh pr view "$N" --repo "$AGT_GITHUB_DEPOT" --json state,author,title --jq '[.state, .author.login, .title] | @tsv') \
  || { echo "✗ PR #$N introuvable sur $AGT_GITHUB_DEPOT" >&2; exit 1; }
IFS=$'\t' read -r ETAT AUTEUR TITRE <<< "$infos"
[[ $ETAT == OPEN ]] || echo "· PR #$N : $ETAT sur GitHub"

TRAVAIL=$(mktemp -d)
ARBRE=$TRAVAIL/arbre
# Références provisoires : la tête de la PR et main de GitHub, retirées à la sortie.
REFS=refs/agt-github/pr-$N
nettoyer() {
  if [[ -d $ARBRE ]]; then git worktree remove --force "$ARBRE" || true; fi
  git update-ref -d "$REFS/tete" 2>/dev/null || true
  git update-ref -d "$REFS/main" 2>/dev/null || true
  trash "$TRAVAIL"
}
trap nettoyer EXIT
URL=${AGT_GITHUB_URL:-https://github.com/$AGT_GITHUB_DEPOT.git}
GITGH=(git -c credential.helper= -c 'credential.helper=!gh auth git-credential')
$GITGH fetch -q --no-tags "$URL" "+refs/pull/$N/head:$REFS/tete" "+refs/heads/main:$REFS/main" \
  || { echo "✗ récupération de la PR #$N depuis $URL impossible" >&2; exit 1; }

# Les commits de la PR : ceux de sa tête que main n'a pas. GitHub ne reçoit qu'un commit par version, la base est
# donc la copie publique dont la PR est partie.
BASE=$(git merge-base "$REFS/tete" "$REFS/main") \
  || { echo "✗ la PR #$N ne part pas de l'historique actuel de main sur GitHub : demander un rebase sur main" >&2; exit 1; }
COMMITS=$(git rev-list --count "$BASE..$REFS/tete")
(( COMMITS > 0 )) || { echo "✗ la PR #$N n'apporte aucun commit absent de main" >&2; exit 1; }
if [[ -n $(git rev-list --merges "$BASE..$REFS/tete") ]]; then
  echo "✗ la PR #$N contient des commits de fusion, que git am ne reprend pas : demander un rebase sur main" >&2; exit 1
fi

# -k des deux côtés : le sujet reste tel quel, préfixe entre crochets compris. La ligne GitHub-PR s'ajoute au message
# de chaque correctif, avant l'application, et git am garde l'auteur et la date ; la date du commit suit celle de l'auteur.
git format-patch -q -k --no-signature -o "$TRAVAIL/patchs" "$BASE..$REFS/tete"
for p in "$TRAVAIL"/patchs/*.patch; do
  git interpret-trailers --in-place --if-exists addIfDifferent --trailer "GitHub-PR: #$N" "$p"
done
git worktree add -q --detach "$ARBRE" "$DEPART"
if ! sortie=$(git -C "$ARBRE" am -3 -k --committer-date-is-author-date "$TRAVAIL"/patchs/*.patch 2>&1); then
  git -C "$ARBRE" am --abort
  echo "✗ la PR #$N ne s'applique pas sur $(git rev-parse --short "$DEPART") :" >&2
  print -r -- "$sortie" | grep -E '^(CONFLICT|Patch failed|error:)' | sed 's/^/    /' >&2
  echo "  rien n'a changé : demander un rebase sur main, ou reprendre la PR à la main" >&2
  exit 1
fi
git branch "$BRANCHE" "$(git -C "$ARBRE" rev-parse HEAD)"

LIEN=https://github.com/$AGT_GITHUB_DEPOT/pull/$N
TITRE_MR="$TITRE (GitHub #$N)"
TEXTE_MR="Reprise de $LIEN, par @$AUTEUR sur GitHub. Fusionner sans squash : publier-copie-github.sh lit l'auteur et la ligne GitHub-PR de chaque commit."
echo "✓ $BRANCHE : $COMMITS commit(s) de la PR #$N (@$AUTEUR) sur $(git rev-parse --short "$DEPART"), auteurs et dates gardés"
echo "  Relire, puis pousser et ouvrir la MR :"
echo "    git log -p $(git rev-parse --short "$DEPART")..$BRANCHE"
echo "    git push -u origin $BRANCHE"
echo "    glab mr create --source-branch $BRANCHE --title ${(qq)TITRE_MR} --description ${(qq)TEXTE_MR}"
echo "  Fusionner sans squash (glab mr merge <id> sans --squash) : un commit écrasé perd son auteur et sa ligne GitHub-PR,"
echo "  et la publication ne créditerait ni ne fermerait la PR."
