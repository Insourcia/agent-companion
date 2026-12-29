#!/bin/zsh
# Fabrique Resources/bundle/AppIcon.icns à partir des dessins de Resources/icon.
# Un dessin par taille, dans le même style : AppIcon.svg sert à partir de 128 px, AppIcon-64.svg
# est épaissi pour 64 px, AppIcon-32.svg et AppIcon-16.svg sont calés sur la grille de pixels.
# À relancer après chaque retouche d'un dessin, puis committer le .icns : la compilation
# (build-app.sh) le copie tel quel et n'a pas besoin de rsvg-convert.
# Dépendance : rsvg-convert (brew install librsvg). iconutil est fourni avec macOS.
set -eu
cd "${0:A:h}/.."
SRC=Resources/icon
OUT=Resources/bundle/AppIcon.icns
command -v rsvg-convert >/dev/null || { echo "✗ rsvg-convert introuvable : brew install librsvg" >&2; exit 1; }

WORK=$(mktemp -d)
SET="$WORK/AppIcon.iconset"
mkdir "$SET"
render() {  # render <dessin> <pixels> <nom dans l'iconset>
  rsvg-convert -w "$2" -h "$2" "$SRC/$1" -o "$SET/$3.png"
}
render AppIcon-16.svg   16 icon_16x16
render AppIcon-32.svg   32 icon_16x16@2x
render AppIcon-32.svg   32 icon_32x32
render AppIcon-64.svg   64 icon_32x32@2x
render AppIcon.svg     128 icon_128x128
render AppIcon.svg     256 icon_128x128@2x
render AppIcon.svg     256 icon_256x256
render AppIcon.svg     512 icon_256x256@2x
render AppIcon.svg     512 icon_512x512
render AppIcon.svg    1024 icon_512x512@2x
iconutil -c icns "$SET" -o "$OUT"
trash "$WORK"
echo "✓ $OUT"
