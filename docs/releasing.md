# Publishing a release

For maintainers, and for a team that builds its own copy and serves updates from its own team space.

## What the publishing Mac needs

The login keychain of the Mac that publishes must hold two items. Back both up somewhere other than that Mac.

- The `Agent Companion Local Signing` certificate (`scripts/make-cert.sh`). Every published version is signed with it. Other Macs do not need to trust it: macOS compares its fingerprint, not its chain of trust, so the permissions you granted are kept from one version to the next.
- Sparkle's EdDSA key (account `agent-companion`), which signs the update feed and the packages. Create it once with `.build/artifacts/sparkle/Sparkle/bin/generate_keys --account agent-companion` (Sparkle's tools arrive with the first `swift build`), and export a copy to back up with `-x <file>`. `scripts/build-app.sh` writes its public half into the app. If the key is lost, no Mac accepts an update any more, and the app has to be reinstalled by hand everywhere.

## Where updates come from

A published package reads its update feed from one of two places, chosen when it is built:

- **GitHub releases** (official packages): with `AGT_GITHUB_DEPOT=<organization>/<name>`, the app reads `https://github.com/<organization>/<name>/releases/latest/download/appcast.xml`, regardless of which team space the Mac is connected to. The repository must be public, so that Macs and Homebrew can read its releases without a GitHub account.
- **A team space server** (a team that publishes its own copy): without `AGT_GITHUB_DEPOT`, the app reads the feed of the team space it is connected to, and `AGT_MAJ_URL` gives the address of the folder the server serves.

These settings, and the location of the server, are specific to the publishing Mac. They are read from the environment or from `~/.config/agent-companion/publication.env`, which is never committed. `scripts/publication-env.sh` lists them.

## Pull requests from GitHub

GitHub only receives the public copy, so a pull request opened there is applied to the development repository, then credited and closed when the next version is published.

1. Review the pull request on GitHub.
2. Run `scripts/importer-pr-github.sh <number>` in the development repository. It fetches the pull request and GitHub's `main`, takes the commits of the pull request that `main` does not have, and applies them with `git am -3` to a new branch `github/pr-<number>` that starts from the current commit. Each commit keeps its author and its dates, and gets a `GitHub-PR: #<number>` trailer. The script works in a throwaway worktree: the current checkout does not change, nothing is pushed, and on a conflict or a merge commit in the pull request it stops and leaves no branch behind. It then prints the `git push` and `glab mr create` commands to run.
3. Review the branch, push it and open the merge request on the development repository. Merge it without squashing: a squashed commit loses the contributor's authorship and the `GitHub-PR` trailer, and the next step would then neither credit nor close the pull request.
4. At the next release, `scripts/publier-copie-github.sh` (step 2 below) credits and closes it, as described there.

## GitHub release steps

1. Change `AgtIdentity.version` in `Sources/AgtCore/Paths.swift`, and commit.
2. Run `scripts/publier-copie-github.sh "Agent Companion <version>"`. It pushes the public copy of the current commit (`scripts/export-public.sh`) to `main` on GitHub as a single commit by `AGT_GITHUB_AUTEUR`, without the development history. The release tag is created on that commit. The commit message ends with trailers:
   - `Source-Commit: <commit>`, the development commit it copies. The next publication reads it back from GitHub's `main` to know where the previous copy stopped. When it is missing, the whole history is read instead.
   - `GitHub-PR: #<number>` for each pull request imported since the previous copy (the `GitHub-PR` trailers of the development commits), except those an earlier copy already cites.
   - `Co-authored-by: <name> <email>` for the authors of those commits, once per email address and without the publisher, so that GitHub shows them among the authors of the commit. The author and committer of the commit stay `AGT_GITHUB_AUTEUR`, and the script still refuses to push if any commit in `main` has another identity.

   After the push, each credited pull request that is still open is closed with a comment that links to the new commit. A pull request already closed is left as it is.
3. Run `AGT_NOTES=notes.md scripts/package-release.sh`. It builds the signed universal zip and its SHA-256 checksum in `build/release/`, then fills `build/release/github/` with what the release needs: the zip, its checksum, the signed feed `appcast.xml` that points to this version, and the Homebrew cask `agent-companion.rb`. The release notes are optional Markdown, shown in the update window.
4. Run `AGT_NOTES=notes.md scripts/publier-release-github.sh`. It creates the release `v<version>` with these three files, checks the files GitHub serves, then updates `Casks/agent-companion.rb` in the tap (`AGT_HOMEBREW_TAP`, `<organization>/homebrew-tap` by default) if that repository exists. It never replaces an existing release: a rebuilt package needs a new version number.

Publishing the release announces the version to every Mac: they read the feed of the latest release.

GitHub shows the account that pushes and publishes in the repository's activity. `publier-copie-github.sh`, `publier-release-github.sh` and `importer-pr-github.sh` refuse to run unless `gh` is signed in as `AGT_GITHUB_COMPTE`, so that they always act under the publisher's own account (`gh auth switch -u <account>`).

To try `publier-copie-github.sh` or `importer-pr-github.sh`, set `AGT_GITHUB_URL` to a local bare repository: both scripts then read from it, and `publier-copie-github.sh` pushes to it, instead of GitHub. `gh` is still called, to check the account and, in `importer-pr-github.sh`, to read the title of the pull request. With `AGT_GITHUB_URL` set, `publier-copie-github.sh` only lists the pull requests it would close. `AGT_GITHUB_PR_ESSAI=1` makes it run `gh pr view` and `gh pr close` all the same, and is meant for a trial with a fake `gh` first in `PATH`, so that nothing reaches GitHub.

## Team space server steps

1. Change `AgtIdentity.version`, and commit.
2. Run `AGT_NOTES=notes.md scripts/package-release.sh` with `AGT_MAJ_URL` set. Besides the zip, it builds the signed feed in `build/release/mises-a-jour/`. Without `AGT_MAJ_URL`, the script does not build a feed for the team space.
3. Run `scripts/publier-mise-a-jour.sh`. It sends the packages the feed cites, then the feed, to the `deploy/mises-a-jour` folder of the team space server, and checks the result through the address the Macs read. Each file is written under a temporary name and then renamed, so a Mac never reads half a file.
4. Publish the zip and its checksum somewhere for new installations.

The build number is part of the package name in this feed, so a package rebuilt for the same version never replaces, under the same address, a file a Mac may be downloading.

## Homebrew tap

The cask lives in a repository of its own, `<organization>/homebrew-tap`, under `Casks/agent-companion.rb`, and installs with `brew install --cask <organization>/tap/agent-companion`, after `brew trust --cask <organization>/tap/agent-companion` (Homebrew 7 refuses to load a cask from a tap you have not trusted). Create it once as a public repository with an empty `Casks/` folder: `publier-release-github.sh` writes the cask at each release. The cask clears the quarantine flag after installation, because the app is not notarized, and declares `auto_updates`: Sparkle updates the app, and Homebrew does not replace it.
