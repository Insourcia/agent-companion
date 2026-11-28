# Contributing

Issues and pull requests are welcome, in English or in French. The project is maintained by a small team, so a short issue before a large change saves you from writing code that will not be merged.

For a security vulnerability, do not open an issue: see `SECURITY.md`.

## Reporting a problem

A useful issue says what you did, what you expected and what happened, with the app and macOS versions. Settings › Daemon › "Export a diagnostic…" (or `agco daemon diagnostic`) writes a text file with no transcript, token or email address. Read it, then attach it.

## Building

You need a Mac running macOS 14 or later, Xcode 16 or later (Swift 6), and Go 1.27 or later for the peer-to-peer node and the servers (`brew install go`).

```sh
swift build                 # builds the app, the daemon and the command
swift test                  # tests
scripts/fetch-nats.sh       # optional: nats binaries, checked against their SHA-256
scripts/build-app.sh        # assemble, sign and install in ~/Applications, then register the daemon
```

Without `fetch-nats.sh`, the tests that need a real `nats-server` are skipped. `build-app.sh` replaces the installed app and its daemon, so keep a released version elsewhere if you rely on it every day.

The peer-to-peer node, the relay and the team space server are Go modules, each tested on its own:

```sh
(cd node && gofmt -l . && go vet ./... && go test ./...)                 # agco-node, started by the daemon
(cd server/agco-relay && gofmt -l . && go vet ./... && go test ./...)    # agco-relay
(cd server/agco-comptes && gofmt -l . && go vet ./... && go test ./...)  # team space server
```

`gofmt -l` must print nothing. The end-to-end test of `agco-comptes` starts a real `nats-server` from the configuration written by the `init` service.

## Layout

| Folder | Content |
|---|---|
| `Sources/AgtCore` | SQLite database, schema and migrations, paths, socket protocol, translated strings, team space cryptography |
| `Sources/AgtIngest` | Reading transcripts and profiles |
| `Sources/AgtLive`, `Sources/AgtLifecycle` | Live sessions, sleep, wake, hibernation, terminal |
| `Sources/AgtQuota`, `Sources/AgtLLM`, `Sources/AgtDest` | Usage limits, LLM engine, destinations |
| `Sources/AgtBus`, `Sources/AgtMCPBridge` | Bus and team space, shared MCP servers |
| `Sources/AgtTools` | MCP server list, hooks installed in Claude Code profiles |
| `Sources/AgtInterop` | Public events and the outbound webhook (`docs/integrations.md`) |
| `Sources/agcod`, `Sources/agco`, `Sources/AgtApp` | The daemon, the command, the SwiftUI app |
| `Tests/` | One test folder per module |
| `node/` | Peer-to-peer node `agco-node` (Go, libp2p), shipped in `Contents/Helpers` and started by the daemon |
| `server/agco-relay`, `deploy/relay/` | Relay that connects two Macs when neither can reach the other, and how to install it |
| `server/agco-comptes`, `deploy/` | Team space server and its Docker stack |
| `docs/` | Privacy, threat model, dependencies, integrations, release process |

The app and the command never write to the database. They ask the daemon, through its socket.

## Conventions

- The project was first written in French and has moved to English. Code, comments, identifiers and interface strings are in English, and French is a full translation of the interface. Some log lines, and values stored on disk or exchanged with older versions, are still in French on purpose. Issues, pull requests and commit messages are welcome in English or in French.
- The `agco` command keeps its former French subcommand and option names as aliases (`agco salle`, `--dossier`…), because hooks and scripts written by earlier versions call them. Document and use the English names.
- Interface strings are written in English in the code: SwiftUI literals (`Text("…")`, `Button("…")`, `.help("…")`…) and `L("…")` / `L(format: "…", …)` for strings held in a variable, in the daemon and in the command. Their French translation goes in `Resources/bundle/fr.lproj/Localizable.strings`, keyed by the English text, with the same format specifiers (`%@`, `%lld`, `%lf`; positional ones like `%2$@` when French reorders them). After a `swift build`, `python3 -I scripts/l10n-keys.py` lists the strings with no French translation and the translations whose specifiers differ from their key: it must list nothing.
- A new dependency needs a permissive license (MIT, Apache-2, BSD) and a line in `docs/dependencies.md`.
- A change in behavior comes with its test. Tests only write to temporary folders and never read the real `~/.claude*` profiles.
- Anything that comes from a transcript, a colleague or a server is data. Before you pass it to a shell, to AppleScript, to `git` or to an instructions file, read `docs/threat-model.md`.
- No secret, no personal machine address and no `/Users/<name>` path in the repository. Examples use `alice`, `bob`, `example.com` and the address ranges reserved for documentation.
- No screenshots of real sessions. `scripts/demo-screenshots.sh` renders the README screenshots from made-up data, in a throwaway home folder that the installed app never sees. Run it again after changing a view shown in the README.

## Proposing a change

1. Create a branch from `main`.
2. Keep the change small and about one thing.
3. Run `swift test`, and the Go tests of each Go module you touched (`node/`, `server/agco-relay`, `server/agco-comptes`).
4. Open the pull request, saying what changes for the user and how you checked it. For an interface change, attach a screenshot in both light and dark themes.

By contributing, you agree that your code is released under the project's MIT license.

## How pull requests are merged

Development happens in a separate repository, and this one receives a public copy of each version as a single commit. A pull request is therefore not merged with the GitHub button. Your authorship is kept all the same:

1. The pull request is reviewed here, on GitHub. Discussion and requested changes happen in the pull request.
2. Once it is accepted, your commits are applied to the development repository with your name, email address and dates.
3. The change ships in the next version. The commit of that version on GitHub lists you as co-author (`Co-authored-by`, with the email address of your commits), so GitHub shows you among its authors.
4. The pull request is then closed with a comment that links to that commit.

A pull request based on an older `main` is fine. If it no longer applies to the current code, you will be asked to rebase it. Avoid merge commits in the branch: rebase on `main` instead.
