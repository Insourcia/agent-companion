# Réglages de la machine qui publie, lus par package-release.sh et publier-mise-a-jour.sh (à sourcer, zsh).
# Ils ne sont pas dans le dépôt : chaque éditeur publie vers ses propres releases ou son propre serveur d'espace.
#   ~/.config/agent-companion/publication.env   une ligne NOM=valeur par réglage, sans guillemets
#   AGT_PUBLICATION_ENV=<fichier>               un autre fichier
# Une variable déjà posée dans l'environnement l'emporte sur le fichier.
#   AGT_MAJ_URL      adresse publique du dossier des mises à jour, celle que lisent les Mac :
#                    https://<serveur de l'espace>/v1/mises-a-jour/
#   AGT_MAJ_HOTE     cible ssh de la machine qui porte la pile Docker (utilisateur@hôte)
#   AGT_MAJ_DOSSIER  dossier deploy/mises-a-jour de la pile sur cette machine, en chemin absolu
#   AGT_MAJ_CT       facultatif : numéro du conteneur Proxmox qui porte la pile (commandes passées par pct exec)
#   AGT_GITHUB_DEPOT dépôt GitHub du code (organisation/nom) : copie publique, pull requests, et releases par défaut
#   AGT_GITHUB_RELEASES facultatif : dépôt GitHub public qui porte les releases, quand le dépôt du code est privé
#                    (défaut : AGT_GITHUB_DEPOT). Posé avec l'un ou l'autre, le paquet lit son flux sur la dernière
#                    release et ignore celui de l'espace d'équipe (package-release.sh)
#   AGT_FLUX_PUBLIC  facultatif : adresse du flux gravée dans l'app (défaut : la dernière release du dépôt des
#                    releases). Une adresse sur notre domaine, redirigée vers les releases, permet de changer de
#                    dépôt sans réinstaller les apps
#   AGT_GITHUB_AUTEUR auteur des commits de la copie publique, « Nom <adresse> » (publier-copie-github.sh)
#   AGT_GITHUB_COMPTE compte GitHub qui pousse et publie les releases : les scripts refusent un autre compte
#   AGT_HOMEBREW_TAP facultatif : dépôt du tap Homebrew (défaut : <organisation>/homebrew-tap), où
#                    publier-release-github.sh met Casks/agent-companion.rb à jour
() {
  local conf=${AGT_PUBLICATION_ENV:-$HOME/.config/agent-companion/publication.env} k v
  [[ -f $conf ]] || return 0
  while IFS='=' read -r k v || [[ -n $k ]]; do
    case $k in
      AGT_MAJ_URL|AGT_MAJ_HOTE|AGT_MAJ_DOSSIER|AGT_MAJ_CT|AGT_GITHUB_DEPOT|AGT_GITHUB_RELEASES|AGT_FLUX_PUBLIC|AGT_HOMEBREW_TAP|AGT_GITHUB_AUTEUR|AGT_GITHUB_COMPTE) [[ -n ${(P)k:-} ]] || export "$k=$v" ;;
    esac
  done < "$conf"
}
# L'adresse sert de préfixe : elle finit par « / ».
[[ -z ${AGT_MAJ_URL:-} || $AGT_MAJ_URL == */ ]] || export AGT_MAJ_URL=$AGT_MAJ_URL/
