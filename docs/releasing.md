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

## GitHub release steps

1. Change `AgtIdentity.version` in `Sources/AgtCore/Paths.swift`, and commit.
2. Run `scripts/publier-copie-github.sh "Agent Companion <version>"`. It pushes the public copy of the current commit (`scripts/export-public.sh`) to `main` on GitHub as a single commit by `AGT_GITHUB_AUTEUR`, without the development history. The release tag is created on that commit.
3. Run `AGT_NOTES=notes.md scripts/package-release.sh`. It builds the signed universal zip and its SHA-256 checksum in `build/release/`, then fills `build/release/github/` with what the release needs: the zip, its checksum, the signed feed `appcast.xml` that points to this version, and the Homebrew cask `agent-companion.rb`. The release notes are optional Markdown, shown in the update window.
4. Run `AGT_NOTES=notes.md scripts/publier-release-github.sh`. It creates the release `v<version>` with these three files, checks the files GitHub serves, then updates `Casks/agent-companion.rb` in the tap (`AGT_HOMEBREW_TAP`, `<organization>/homebrew-tap` by default) if that repository exists. It never replaces an existing release: a rebuilt package needs a new version number.

Publishing the release announces the version to every Mac: they read the feed of the latest release.

GitHub shows the account that pushes and publishes in the repository's activity. Both scripts refuse to run unless `gh` is signed in as `AGT_GITHUB_COMPTE`, so that they always act under the publisher's own account (`gh auth switch -u <account>`).

## Team space server steps

1. Change `AgtIdentity.version`, and commit.
2. Run `AGT_NOTES=notes.md scripts/package-release.sh` with `AGT_MAJ_URL` set. Besides the zip, it builds the signed feed in `build/release/mises-a-jour/`. Without `AGT_MAJ_URL`, the script does not build a feed for the team space.
3. Run `scripts/publier-mise-a-jour.sh`. It sends the packages the feed cites, then the feed, to the `deploy/mises-a-jour` folder of the team space server, and checks the result through the address the Macs read. Each file is written under a temporary name and then renamed, so a Mac never reads half a file.
4. Publish the zip and its checksum somewhere for new installations.

The build number is part of the package name in this feed, so a package rebuilt for the same version never replaces, under the same address, a file a Mac may be downloading.

## Homebrew tap

The cask lives in a repository of its own, `<organization>/homebrew-tap`, under `Casks/agent-companion.rb`, and installs with `brew install --cask <organization>/tap/agent-companion`, after `brew trust --cask <organization>/tap/agent-companion` (Homebrew 7 refuses to load a cask from a tap you have not trusted). Create it once as a public repository with an empty `Casks/` folder: `publier-release-github.sh` writes the cask at each release. The cask clears the quarantine flag after installation, because the app is not notarized, and declares `auto_updates`: Sparkle updates the app, and Homebrew does not replace it.
