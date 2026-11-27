# Vérifie que gh agit sous le compte de l'éditeur (AGT_GITHUB_COMPTE), à sourcer après publication-env.sh.
# Le compte qui pousse ou publie une release apparaît dans l'activité publique du dépôt.
() {
  local actuel
  [[ -n ${AGT_GITHUB_COMPTE:-} ]] || { echo "✗ AGT_GITHUB_COMPTE absent (voir scripts/publication-env.sh)" >&2; exit 1; }
  actuel=$(gh api user --jq .login 2>/dev/null) || { echo "✗ gh n'est pas connecté" >&2; exit 1; }
  [[ $actuel == "$AGT_GITHUB_COMPTE" ]] || {
    echo "✗ gh agit sous $actuel, pas sous $AGT_GITHUB_COMPTE : gh auth switch -u $AGT_GITHUB_COMPTE" >&2; exit 1; }
}
