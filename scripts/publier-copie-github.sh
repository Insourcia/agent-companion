#!/bin/zsh
# Pousse la copie publique du commit courant (scripts/export-public.sh) sur la branche main du dépôt GitHub, en un
# commit au nom de l'éditeur. L'historique de développement ne part pas : il porte les noms et adresses des auteurs.
#   scripts/publier-copie-github.sh "<message>"
# Réglages (environnement ou ~/.config/agent-companion/publication.env, voir scripts/publication-env.sh) :
#   AGT_GITHUB_DEPOT   dépôt cible (organisation/nom)
#   AGT_GITHUB_AUTEUR  auteur et auteur du commit, « Nom <adresse> ». Une adresse rattachée à aucun compte GitHub
#                      s'affiche comme un simple nom, sans lien vers personne.
#   AGT_GITHUB_COMPTE  compte GitHub qui pousse (et publie les releases) : le script refuse si gh est connecté sous
#                      un autre. GitHub affiche ce compte dans l'activité du dépôt, d'où un compte dédié à l'éditeur.
set -eu
cd "${0:A:h}/.."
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
SOURCE=$(git rev-parse --short HEAD)
# Identifiants : ceux du compte vérifié par gh. AGT_GITHUB_URL sert à essayer le script sur un dépôt local.
URL=${AGT_GITHUB_URL:-https://github.com/$AGT_GITHUB_DEPOT.git}
GITGH=(git -c credential.helper= -c 'credential.helper=!gh auth git-credential')
$GITGH clone -q "$URL" "$TRAVAIL/depot" 2>/dev/null || { echo "✗ clonage de $URL impossible" >&2; exit 1; }
cd "$TRAVAIL/depot"
git checkout -q -B main
# L'arbre devient exactement la copie : fichiers retirés compris.
git rm -rq --ignore-unmatch . >/dev/null
rsync -a "$TRAVAIL/copie/" ./
git add -A
if git diff --cached --quiet; then
  echo "· rien de neuf par rapport à $AGT_GITHUB_DEPOT"; exit 0
fi
GIT_AUTHOR_NAME=$NOM GIT_AUTHOR_EMAIL=$MAIL GIT_COMMITTER_NAME=$NOM GIT_COMMITTER_EMAIL=$MAIL \
  git -c commit.gpgsign=false commit -q -m "$MESSAGE"
# Contrôle avant d'envoyer : aucun commit de la branche ne porte une autre identité.
autres=$(git log --format='%an <%ae>%n%cn <%ce>' | sort -u | grep -vxF "$NOM <$MAIL>" || true)
[[ -z $autres ]] || { echo "✗ commits sous une autre identité dans main :" >&2; print -r -- "$autres" >&2; exit 1; }
$GITGH push -q origin main
echo "✓ $AGT_GITHUB_DEPOT : $(git rev-parse --short HEAD), copie de $SOURCE, au nom de $NOM"
