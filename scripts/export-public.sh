#!/bin/zsh
# Copie publique du dépôt : l'arbre du commit courant sans ce que .gitattributes marque `export-ignore`, puis un
# contrôle qui refuse la copie si elle contient encore une adresse privée, un chemin personnel ou une clé.
#   scripts/export-public.sh <dossier>     le dossier doit être absent ou vide
# Le contrôle cherche des formes (nom de tailnet, adresse de réseau local, dossier personnel, clé privée). Des motifs
# propres à une machine s'ajoutent, un par ligne, dans ~/.config/agent-companion/export-interdits.txt (jamais versionné).
set -eu
cd "${0:A:h}/.."
DEST=${1:?usage : scripts/export-public.sh <dossier>}
if [[ -e $DEST && -n $(ls -A "$DEST" 2>/dev/null) ]]; then
  echo "✗ $DEST n'est pas vide" >&2; exit 1
fi
if [[ -n $(git status --porcelain --untracked-files=no) ]]; then
  echo "✗ fichiers suivis modifiés : committer d'abord, la copie est celle d'un commit" >&2; exit 1
fi
mkdir -p "$DEST"
git archive --format=tar HEAD | tar -x -C "$DEST"

# Dossiers personnels admis : ceux des exemples et des tests.
ADMIS='[a-z]|moi|toi|quelquun|alice|bob|Shared'
motifs=(
  '[a-z0-9-]+\.tail[0-9a-f]{4,}\.ts\.net'
  '\b192\.168\.[0-9]{1,3}\.[0-9]{1,3}\b'
  '\b100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.[0-9]{1,3}\.[0-9]{1,3}\b'
  'BEGIN [A-Z ]*PRIVATE KEY-----$'
)
PERSO=${AGT_EXPORT_INTERDITS:-$HOME/.config/agent-companion/export-interdits.txt}
[[ -f $PERSO ]] && motifs+=(${(f)"$(grep -v '^[[:space:]]*\(#\|$\)' "$PERSO")"})
fuites=0
for m in $motifs; do
  if r=$(grep -rnIE -e "$m" "$DEST" 2>/dev/null); then
    fuites=1; echo "✗ motif interdit : $m" >&2; print -r -- "$r" | sed "s|^$DEST/|    |" | cut -c1-200 >&2
  fi
done
if r=$(grep -rnIoE '/Users/[A-Za-z0-9._-]+' "$DEST" | grep -vE "/Users/($ADMIS)\$"); then
  fuites=1; echo "✗ dossier personnel :" >&2; print -r -- "$r" | sed "s|^$DEST/|    |" >&2
fi
# Jetons de services (GitLab, GitHub, Slack, Anthropic, OpenAI, AWS, JWT, ClickUp, Notion, Resend, OpenBao, age,
# graines NATS). Les faux jetons des tests se reconnaissent à une suite (abcdefghij, ABCDEFGHIJ, 1234567890) ;
# l'exemple de jwt.io (sujet 1234567890) est admis. La valeur trouvée n'est pas affichée, seulement son emplacement.
JETONS='glpat-[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{36,}|github_pat_[A-Za-z0-9_]{22,}|xox[abprs]-[0-9A-Za-z-]{10,}|sk-ant-[A-Za-z0-9_-]{20,}|sk-(proj-)?[A-Za-z0-9]{32,}|AKIA[0-9A-Z]{16}|eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}|pk_[0-9]{4,}_[A-Z0-9]{20,}|ntn_[A-Za-z0-9]{30,}|secret_[A-Za-z0-9]{40,}|re_[A-Za-z0-9]{8,}_[A-Za-z0-9]{16,}|hvs\.[A-Za-z0-9_-]{24,}|AGE-SECRET-KEY-1[0-9A-Z]{20,}|\bS[UAONCXP][A-Z2-7]{56}\b'
FAUX='abcdefghij|ABCDEFGHIJ|0123456789|1234567890|eyJzdWIiOiIxMjM0NTY3ODkwIn0'
if r=$(grep -rnIoE -e "$JETONS" "$DEST" | grep -vE -e "$FAUX"); then
  fuites=1; echo "✗ jeton de service :" >&2; print -r -- "$r" | sed -E "s|^$DEST/||; s|^([^:]+:[0-9]+):(.{0,8}).*|    \1 (\2…)|" >&2
fi
if (( fuites )); then
  echo "✗ copie refusée : corriger les fichiers ou compléter .gitattributes, puis relancer sur un dossier vide" >&2; exit 1
fi
echo "✓ $DEST : $(find "$DEST" -type f | wc -l | tr -d ' ') fichiers, commit $(git rev-parse --short HEAD), aucun motif interdit"
