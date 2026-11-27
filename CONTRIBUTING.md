# Contributing

Issues and pull requests are welcome. The project is maintained by a small team, so a short issue before a large change saves you from writing code that will not be merged.

For a security vulnerability, do not open an issue: see `SECURITY.md`.

## Reporting a problem

A useful issue says what you did, what you expected and what happened, with the app and macOS versions. Settings › Daemon › "Export a diagnostic…" (or `agco daemon diagnostic`) writes a text file with no transcript, token or email address. Read it, then attach it.

## Building

You need a Mac running macOS 14 or later and Xcode 16 or later (Swift 6).

```sh
swift build                 # builds the app, the daemon and the command
swift test                  # tests
scripts/fetch-nats.sh       # optional: nats binaries, checked against their SHA-256
scripts/build-app.sh        # assemble, sign and install in ~/Applications, then register the daemon
```

Without `fetch-nats.sh`, the tests that need a real `nats-server` are skipped. `build-app.sh` replaces the installed app and its daemon, so keep a released version elsewhere if you rely on it every day.

The team space server is written in Go (`server/agco-comptes`):

```sh
cd server/agco-comptes
gofmt -l . && go vet ./... && go test ./...
```

Its end-to-end test starts a real `nats-server` from the configuration written by the `init` service.

## Layout

| Folder | Content |
|---|---|
| `Sources/AgtCore` | SQLite database, schema and migrations, paths, socket protocol, translated strings, team space cryptography |
| `Sources/AgtIngest` | Reading transcripts and profiles |
| `Sources/AgtLive`, `Sources/AgtLifecycle` | Live sessions, sleep, wake, hibernation, terminal |
| `Sources/AgtQuota`, `Sources/AgtLLM`, `Sources/AgtDest` | Usage limits, LLM engine, destinations |
| `Sources/AgtBus`, `Sources/AgtMCPBridge` | Bus and team space, shared MCP servers |
| `Sources/agcod`, `Sources/agco`, `Sources/AgtApp` | The daemon, the command, the SwiftUI app |
| `Tests/` | One test folder per module |
| `server/agco-comptes`, `deploy/` | Team space server and its Docker stack |
| `docs/` | Privacy, threat model, dependencies, release process |

The app and the command never write to the database. They ask the daemon, through its socket.

## Conventions

- The project was written in French. Comments and commit messages are in French, and they stay that way. Issues and pull requests are welcome in English or in French.
- Interface strings are written in French in the code, where they serve as keys. Their English translation goes in `Resources/bundle/en.lproj/Localizable.strings`. After a `swift build`, `python3 -I scripts/l10n-keys.py` lists the keys with no translation: there must be none left.
- A new dependency needs a permissive license (MIT, Apache-2, BSD) and a line in `docs/dependencies.md`.
- A change in behavior comes with its test. Tests only write to temporary folders and never read the real `~/.claude*` profiles.
- Anything that comes from a transcript, a colleague or a server is data. Before you pass it to a shell, to AppleScript, to `git` or to an instructions file, read `docs/threat-model.md`.
- No secret, no personal machine address and no `/Users/<name>` path in the repository. Examples use `alice`, `bob`, `example.com` and the address ranges reserved for documentation.
- No screenshots of real sessions. `scripts/demo-screenshots.sh` renders the README screenshots from made-up data, in a throwaway home folder that the installed app never sees. Run it again after changing a view shown in the README.

## Proposing a change

1. Create a branch from `main`.
2. Keep the change small and about one thing.
3. Run `swift test`, and the Go tests if you touched the server.
4. Open the pull request, saying what changes for the user and how you checked it. For an interface change, attach a screenshot in both light and dark themes.

By contributing, you agree that your code is released under the project's MIT license.
