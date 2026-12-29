#!/bin/zsh
# Pousse la copie publique du commit courant (scripts/export-public.sh) sur la branche main du dépôt GitHub, en un
# commit au nom de l'éditeur. L'historique de développement ne part pas : il porte les noms et adresses des auteurs.
#   scripts/publier-copie-github.sh "<message>"
# Le commit note son commit source (Source-Commit). Les PR de GitHub reprises depuis la copie précédente
# (scripts/importer-pr-github.sh, ligne GitHub-PR des commits) y sont citées et leurs auteurs y figurent en coauteurs
# (Co-authored-by). Après l'envoi, chaque PR encore ouverte est fermée, avec un commentaire qui renvoie à ce commit.
# Réglages (environnement ou ~/.config/agent-companion/publication.env, voir scripts/publication-env.sh) :
#   AGT_GITHUB_DEPOT   dépôt cible (organisation/nom)
#   AGT_GITHUB_AUTEUR  auteur et auteur du commit, « Nom <adresse> ». Une adresse rattachée à aucun compte GitHub
#                      s'affiche comme un simple nom, sans lien vers personne.
#   AGT_GITHUB_COMPTE  compte GitHub qui pousse (et publie les releases) : le script refuse si gh est connecté sous
#                      un autre. GitHub affiche ce compte dans l'activité du dépôt, d'où un compte dédié à l'éditeur.
# Essai sur un dépôt local : AGT_GITHUB_URL remplace l'adresse du dépôt. Les PR ne sont alors ni commentées ni
# fermées, seulement listées, sauf avec AGT_GITHUB_PR_ESSAI=1, réservé à un essai avec un faux gh dans le PATH.
set -eu
cd "${0:A:h}/.."
RACINE=$PWD
source scripts/publication-env.sh
MESSAGE=${1:?usage : scripts/publier-copie-github.sh "<message>"}
for v in AGT_GITHUB_DEPOT AGT_GITHUB_AUTEUR AGT_GITHUB_COMPTE; do
  [[ -n ${(P)v:-} ]] || { echo "✗ $v absent (voir scripts/publication-env.sh)" >&2; exit 1; }
done
[[ $AGT_GITHUB_AUTEUR =~ '^[^<>]+ <[^<>@ ]+@[^<> ]+>$' ]] || { echo "✗ AGT_GITHUB_AUTEUR : « Nom <adresse> » attendu" >&2; exit 1; }
source scripts/github-compte.sh
NOM=${AGT_GITHUB_AUTEUR% <*}
MAIL=${${AGT_GITHUB_AUTEUR#*<}%>}

TRAVAIL=$(mktemp -d)
trap 'trash "$TRAVAIL"' EXIT
scripts/export-public.sh "$TRAVAIL/copie"
SOURCE=$(git rev-parse --short=12 HEAD)
# Identifiants : ceux du compte vérifié par gh. AGT_GITHUB_URL sert à essayer le script sur un dépôt local.
URL=${AGT_GITHUB_URL:-https://github.com/$AGT_GITHUB_DEPOT.git}
GITGH=(git -c credential.helper= -c 'credential.helper=!gh auth git-credential')
$GITGH clone -q "$URL" "$TRAVAIL/depot" 2>/dev/null || { echo "✗ clonage de $URL impossible" >&2; exit 1; }
cd "$TRAVAIL/depot"
git checkout -q -B main

# PR reprises depuis la copie précédente : les commits de développement qui portent une ligne GitHub-PR, entre le
# Source-Commit de main et le commit courant. Sans Source-Commit connu ici, tout l'historique est lu. Une PR que main
# cite déjà n'est jamais reprise une deuxième fois.
PRECEDENT=$(git log -1 --format='%(trailers:key=Source-Commit,valueonly)' 2>/dev/null | head -1)
if [[ $PRECEDENT =~ '^[0-9a-f]{7,40}$' ]] && git -C "$RACINE" rev-parse -q --verify "$PRECEDENT^{commit}" >/dev/null; then
  PLAGE=$PRECEDENT..HEAD
else
  PLAGE=HEAD
  echo "· pas de Source-Commit connu dans main sur GitHub : PR cherchées dans tout l'historique"
fi
deja=(${(f)"$(git log --format='%(trailers:key=GitHub-PR,valueonly)' 2>/dev/null | tr -d '# ')"})
typeset -aU prs
typeset -a coauteurs
typeset -A vus
# Séparateur 0x1f : un champ vide reste un champ (une tabulation compterait comme une espace).
while IFS=$'\x1f' read -r mail nom refs; do
  nouvelles=()
  for n in ${(s:,:)${refs//[# ]/}}; do
    if [[ $n == <1-> ]] && (( ! ${deja[(Ie)$n]} )); then nouvelles+=($n); fi
  done
  (( ${#nouvelles} )) || continue
  prs+=($nouvelles)
  # Un coauteur par adresse, l'éditeur excepté : il signe déjà le commit.
  if [[ ${(L)mail} != ${(L)MAIL} && -z ${vus[${(L)mail}]:-} ]]; then
    vus[${(L)mail}]=1
    coauteurs+=("Co-authored-by: $nom <$mail>")
  fi
done < <(git -C "$RACINE" log --reverse --no-merges --format='%ae%x1f%an%x1f%(trailers:key=GitHub-PR,valueonly,separator=%x2C)' $PLAGE)
lignes=("Source-Commit: $SOURCE")
for n in $prs; do lignes+=("GitHub-PR: #$n"); done
lignes+=($coauteurs)
if (( ${#prs} )); then echo "· PR reprises : #${(j:, #:)prs}, ${#coauteurs} coauteur(s)"; fi

# L'arbre devient exactement la copie : fichiers retirés compris.
git rm -rq --ignore-unmatch . >/dev/null
rsync -a "$TRAVAIL/copie/" ./
git add -A
if git diff --cached --quiet; then
  echo "· rien de neuf par rapport à $AGT_GITHUB_DEPOT"; exit 0
fi
# Les lignes de fin (Source-Commit, GitHub-PR, Co-authored-by) sont dans le message : l'auteur et l'auteur du commit
# restent l'éditeur.
GIT_AUTHOR_NAME=$NOM GIT_AUTHOR_EMAIL=$MAIL GIT_COMMITTER_NAME=$NOM GIT_COMMITTER_EMAIL=$MAIL \
  git -c commit.gpgsign=false commit -q -m "$MESSAGE" -m "${(F)lignes}"
# Contrôle avant d'envoyer : aucun commit de la branche ne porte une autre identité.
autres=$(git log --format='%an <%ae>%n%cn <%ce>' | sort -u | grep -vxF "$NOM <$MAIL>" || true)
[[ -z $autres ]] || { echo "✗ commits sous une autre identité dans main :" >&2; print -r -- "$autres" >&2; exit 1; }
$GITGH push -q origin main
COMMIT=$(git rev-parse HEAD)
echo "✓ $AGT_GITHUB_DEPOT : ${COMMIT[1,7]}, copie de $SOURCE, au nom de $NOM"

# GitHub ne reçoit qu'un commit par version : une PR n'y est jamais fusionnée. Chaque PR reprise et encore ouverte
# est fermée, avec un commentaire qui renvoie au commit où son auteur est crédité.
(( ${#prs} )) || exit 0
LIEN=https://github.com/$AGT_GITHUB_DEPOT/commit/$COMMIT
TEXTE="Thank you for this contribution. It was applied to the development repository and ships in $LIEN ($MESSAGE), where you are credited as co-author. This repository receives one commit per version, so pull requests are closed rather than merged."
if [[ -n ${AGT_GITHUB_URL:-} && ${AGT_GITHUB_PR_ESSAI:-} != 1 ]]; then
  echo "· essai (AGT_GITHUB_URL) : PR #${(j:, #:)prs} ni commentées ni fermées"; exit 0
fi
echecs=0
for n in $prs; do
  if ! etat=$(gh pr view "$n" --repo "$AGT_GITHUB_DEPOT" --json state --jq .state); then
    echo "✗ PR #$n : état illisible, à fermer à la main avec un lien vers $LIEN" >&2; echecs=1; continue
  fi
  if [[ $etat != OPEN ]]; then
    echo "· PR #$n : $etat, laissée telle quelle"; continue
  fi
  if gh pr close "$n" --repo "$AGT_GITHUB_DEPOT" --comment "$TEXTE" >/dev/null; then
    echo "✓ PR #$n fermée, avec un lien vers ${COMMIT[1,7]}"
  else
    echo "✗ PR #$n : fermeture impossible, à faire à la main avec un lien vers $LIEN" >&2; echecs=1
  fi
done
exit $echecs
