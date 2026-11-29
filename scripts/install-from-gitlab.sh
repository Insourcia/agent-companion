#!/bin/zsh
# Installs or updates Agent Companion from the releases of the GitLab project, for its members, while the GitHub
# releases (and so the automatic updates) are private. Needs glab, signed in to an account that can read the project.
#   scripts/install-from-gitlab.sh            latest release
#   scripts/install-from-gitlab.sh v0.5.8     a given release
# Without a checkout of the repository (<project> URL-encoded, group%2Fname):
#   glab api 'projects/<project>/repository/files/scripts%2Finstall-from-gitlab.sh/raw?ref=main' | AGT_GITLAB_PROJECT=group/name zsh
# It checks the download's SHA-256, quits the app, replaces it where it is installed (/Applications by default), clears
# the quarantine flag, then reopens it and restarts its daemon. The replaced copy goes to the Trash.
#   AGT_GITLAB_PROJECT   project path, group/name (default: the origin remote of the checkout holding this script)
set -eu
PROJECT=${AGT_GITLAB_PROJECT:-}
if [[ -z $PROJECT && -f ${0:A:h}/../.git || -z $PROJECT && -d ${0:A:h}/../.git ]]; then
  PROJECT=$(git -C "${0:A:h}/.." remote get-url origin 2>/dev/null | sed -E 's#^(https://[^/]+/|git@[^:]+:)##; s#\.git$##')
fi
[[ $PROJECT =~ '^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)+$' ]] || { echo "✗ GitLab project unknown: set AGT_GITLAB_PROJECT=group/name" >&2; exit 1; }
command -v glab >/dev/null || { echo "✗ glab is missing: brew install glab, then glab auth login" >&2; exit 1; }
glab auth status >/dev/null 2>&1 || { echo "✗ glab is not signed in: glab auth login" >&2; exit 1; }
TAG=${1:-$(glab release list -R "$PROJECT" -F json 2>/dev/null \
  | /usr/bin/python3 -c 'import json,sys; r=[x for x in json.load(sys.stdin) if not x.get("upcoming_release")]; print(r[0]["tag_name"] if r else "")')}
[[ $TAG =~ '^v[0-9]+(\.[0-9]+)+$' ]] || { echo "✗ no release found on $PROJECT (${TAG:-none})" >&2; exit 1; }
VERSION=${TAG#v}
ZIP=Agent-Companion-$VERSION.zip

DIR=$(mktemp -d)
trap '[[ -d $DIR ]] && mv "$DIR" ~/.Trash/ 2>/dev/null || true' EXIT
cd "$DIR"
echo "· downloading $TAG from $PROJECT"
glab release download "$TAG" -R "$PROJECT" --asset-name "$ZIP" >/dev/null
glab release download "$TAG" -R "$PROJECT" --asset-name "$ZIP.sha256" >/dev/null
shasum -a 256 -c "$ZIP.sha256" >/dev/null || { echo "✗ wrong SHA-256 for $ZIP: nothing installed" >&2; exit 1; }
ditto -x -k "$ZIP" unzipped
NEW="unzipped/Agent Companion.app"
[[ -d $NEW ]] || { echo "✗ $ZIP holds no Agent Companion.app" >&2; exit 1; }

# Where the app is installed now: the copy Launch Services knows, else /Applications.
DEST=$(mdfind "kMDItemCFBundleIdentifier == 'app.agentcompanion'" 2>/dev/null \
  | grep -E '^(/Applications|'"$HOME"'/Applications)/Agent Companion\.app$' | head -1 || true)
DEST=${DEST:-/Applications/Agent Companion.app}
if [[ -d $DEST ]]; then
  OLD=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$DEST/Contents/Info.plist" 2>/dev/null || echo "?")
  echo "· replacing $OLD with $VERSION in ${DEST:h}"
  osascript -e 'tell application id "app.agentcompanion" to quit' >/dev/null 2>&1 || true
  for _ in {1..20}; do pgrep -f "Agent Companion.app/Contents/MacOS/" >/dev/null || break; sleep 0.5; done
  mv "$DEST" ~/.Trash/"Agent Companion $OLD $(date +%H%M%S).app"
fi
ditto "$NEW" "$DEST"
xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true
open "$DEST"
# The app reloads the daemon's LaunchAgent at launch; a restart makes the running daemon the new one at once.
sleep 3
launchctl kickstart -k "gui/$(id -u)/app.agentcompanion.daemon" >/dev/null 2>&1 || true
echo "✓ Agent Companion $VERSION installed in ${DEST:h}"
echo "  If wake-ups should show the new notice: reinstall the hooks from Settings, or run agco hook install --write"
