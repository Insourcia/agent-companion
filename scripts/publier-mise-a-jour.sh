#!/bin/zsh
# Publie sur le serveur de l'espace d'équipe (écart 97) ce que scripts/package-release.sh a préparé dans
# build/release/mises-a-jour/ : d'abord les paquets que cite appcast.xml et qui manquent au serveur, ensuite le flux,
# pour qu'un Mac qui lit le flux trouve toujours le paquet qu'il cite. Chaque fichier est écrit sous un nom provisoire
# puis renommé : jamais lu à moitié.
#   scripts/publier-mise-a-jour.sh
# Où envoyer : AGT_MAJ_URL, AGT_MAJ_HOTE, AGT_MAJ_DOSSIER et, pour une pile dans un conteneur Proxmox, AGT_MAJ_CT.
# Ces réglages sont propres à la machine qui publie : environnement ou ~/.config/agent-companion/publication.env
# (scripts/publication-env.sh). L'envoi passe par ssh, puis par pct exec quand AGT_MAJ_CT est posé.
set -eu
cd "${0:A:h}/.."
source scripts/publication-env.sh
for v in AGT_MAJ_URL AGT_MAJ_HOTE AGT_MAJ_DOSSIER; do
  [[ -n ${(P)v:-} ]] || { echo "✗ $v absent : le poser dans l'environnement ou dans ~/.config/agent-companion/publication.env (scripts/publication-env.sh)" >&2; exit 1; }
done
HOTE=$AGT_MAJ_HOTE
CT=${AGT_MAJ_CT:-}
DOSSIER=${AGT_MAJ_DOSSIER%/}
URL=$AGT_MAJ_URL
# Ces valeurs entrent dans une commande lancée sur le serveur : pas d'espace ni de guillemet.
[[ $URL == https://* || $URL == http://127.0.0.1[:/]* || $URL == http://localhost[:/]* ]] || { echo "✗ AGT_MAJ_URL : https attendu ($URL)" >&2; exit 1; }
[[ $HOTE =~ '^[A-Za-z0-9._@:-]+$' && $HOTE != -* ]] || { echo "✗ AGT_MAJ_HOTE : utilisateur@hôte attendu" >&2; exit 1; }
[[ $DOSSIER =~ '^/[A-Za-z0-9._/@+-]+$' ]] || { echo "✗ AGT_MAJ_DOSSIER : chemin absolu sans espace attendu" >&2; exit 1; }
[[ -z $CT || $CT =~ '^[0-9]+$' ]] || { echo "✗ AGT_MAJ_CT : numéro de conteneur attendu" >&2; exit 1; }
SUR_SERVEUR=${CT:+pct exec $CT -- }
MAJ=build/release/mises-a-jour
FLUX=$MAJ/appcast.xml
[[ -f $FLUX ]] || { echo "✗ $FLUX absent : lancer scripts/package-release.sh" >&2; exit 1; }
paquets=(${(f)"$(grep -o 'url="[^"]*\.zip"' "$FLUX" | sed 's|.*/||; s|"$||')"})
(( ${#paquets} )) || { echo "✗ $FLUX ne cite aucun paquet" >&2; exit 1; }
for p in $paquets; do
  [[ $p =~ '^[A-Za-z0-9._-]+\.zip$' ]] || { echo "✗ nom de paquet inattendu dans $FLUX : $p" >&2; exit 1; }
done

# Taille annoncée par le serveur (requête HEAD), rien si le fichier n'y est pas.
taille_distante() {
  local r
  r=$(curl -sS --head -o /dev/null -w '%{http_code} %header{content-length}' "${URL}$1" 2>/dev/null) || return 0
  [[ ${r%% *} == 200 ]] && print -r -- "${r#* }"
  return 0
}
envoyer() {
  local src=$1 nom=$2
  ssh "$HOTE" "${SUR_SERVEUR}sh -c 'mkdir -p $DOSSIER && cat > $DOSSIER/.$nom.part && chmod 0644 $DOSSIER/.$nom.part && mv $DOSSIER/.$nom.part $DOSSIER/$nom'" < "$src"
  echo "› $nom envoyé"
}

for p in $paquets; do
  distante=$(taille_distante "$p")
  if [[ ! -f $MAJ/$p ]]; then
    [[ -n $distante ]] || { echo "✗ $p cité par le flux, absent d'ici comme du serveur" >&2; exit 1; }
    continue
  fi
  locale=$(stat -f %z "$MAJ/$p")
  if [[ $distante == "$locale" ]]; then
    echo "· $p déjà sur le serveur"; continue
  fi
  envoyer "$MAJ/$p" "$p"
  [[ $(taille_distante "$p") == "$locale" ]] || { echo "✗ ${URL}$p n'a pas la taille du paquet local" >&2; exit 1; }
done
envoyer "$FLUX" appcast.xml
# Vérifié par l'adresse que lisent les Mac : le flux servi est, à l'octet près, celui d'ici.
[[ $(curl -fsS "${URL}appcast.xml" | shasum -a 256 | cut -d' ' -f1) == $(shasum -a 256 < "$FLUX" | cut -d' ' -f1) ]] \
  || { echo "✗ ${URL}appcast.xml diffère du flux local" >&2; exit 1; }
echo "✓ flux publié : ${URL}appcast.xml (paquets cités : ${(j:, :)paquets})"
