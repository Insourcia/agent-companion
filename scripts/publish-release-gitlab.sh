#!/bin/zsh
# Publishes the package built by package-release.sh as a release of the GitLab project, so that the project's
# members can install it with scripts/install-from-gitlab.sh while the GitHub releases are private.
#   scripts/publish-release-gitlab.sh                      release v<version> with the zip and its checksum
#   AGT_NOTES=notes.md scripts/publish-release-gitlab.sh   same notes as the feed, as the release text
# The tag points to the commit the package was built from (HEAD), which must already be on the GitLab remote.
# An existing release is never replaced: a rebuilt package takes a new version number.
#   AGT_GITLAB_PROJECT   project path (default: the origin remote's path, for example group/agent-companion)
set -eu
cd "${0:A:h}/.."
command -v glab >/dev/null || { echo "✗ glab is missing (brew install glab, then glab auth login)" >&2; exit 1; }
PROJECT=${AGT_GITLAB_PROJECT:-$(git remote get-url origin | sed -E 's#^(https://[^/]+/|git@[^:]+:)##; s#\.git$##')}
[[ $PROJECT =~ '^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)+$' ]] || { echo "✗ GitLab project: group/name expected ($PROJECT)" >&2; exit 1; }
APP="build/Agent Companion.app"
VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")
ZIP=build/release/Agent-Companion-$VERSION.zip
[[ -f $ZIP && -f $ZIP.sha256 ]] || { echo "✗ $ZIP or its .sha256 is missing: run package-release.sh" >&2; exit 1; }
(cd build/release && shasum -a 256 -c "${ZIP:t}.sha256" >/dev/null) || { echo "✗ wrong SHA-256 for $ZIP" >&2; exit 1; }
TAG=v$VERSION
COMMIT=$(git rev-parse HEAD)
if glab release view "$TAG" -R "$PROJECT" >/dev/null 2>&1; then
  echo "✗ release $TAG already exists on $PROJECT: change AgtIdentity.version" >&2; exit 1
fi
git branch -r --contains "$COMMIT" | grep -q . || { echo "✗ commit ${COMMIT:0:7} is not on the remote: merge it first" >&2; exit 1; }

notes=(--notes "")
[[ -n ${AGT_NOTES:-} ]] && { [[ -f $AGT_NOTES ]] || { echo "✗ notes not found: $AGT_NOTES" >&2; exit 1; }; notes=(--notes-file "$AGT_NOTES") }
glab release create "$TAG" -R "$PROJECT" --ref "$COMMIT" --name "Agent Companion $VERSION" "${notes[@]}" \
  "$ZIP" "$ZIP.sha256" >/dev/null

# Check: what the release serves is what was built.
CHECK=$(mktemp -d)
(cd "$CHECK" && glab release download "$TAG" -R "$PROJECT" --asset-name "${ZIP:t}.sha256" >/dev/null)
cmp -s "$CHECK/${ZIP:t}.sha256" "$ZIP.sha256" || { trash "$CHECK"; echo "✗ the release's checksum differs from the local one" >&2; exit 1; }
trash "$CHECK"
echo "✓ release $TAG published on $PROJECT (commit ${COMMIT:0:7}): members install it with scripts/install-from-gitlab.sh"
