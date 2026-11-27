# Dependencies

Rule: permissive licenses only (MIT, Apache-2, BSD). Each dependency is justified here: its license, how active the project is, and what it saves us from writing.

| Dependency | Resolved version | License | Role |
|---|---|---|---|
| GRDB.swift | 7.12.0 | MIT | SQLite access: `DatabasePool` (daemon), read-only `DatabaseQueue` (app, CLI), migrations, WAL |
| swift-argument-parser | 1.8.2 | Apache-2.0 | `agco` CLI: subcommands, help |
| `nats`, `nats-server` | pinned in `scripts/versions.env` | Apache-2.0 | Local bus: bundled in `Contents/Helpers` when `scripts/fetch-nats.sh` has downloaded them, license in `Contents/Resources/Licenses` |
| Sparkle | 2.10.1 | MIT (third parties: bsdiff BSD-2, sais-lite MIT, ed25519 zlib) | Automatic updates: `Contents/Frameworks/Sparkle.framework`, without its XPC services (the app is not sandboxed). Its `generate_appcast` and `sign_update` tools sign the feed and the published packages |

The app bundle carries the licenses of everything it compiles or bundles, in `Contents/Resources/Licenses` (`scripts/build-app.sh`).

**Sparkle** is the update framework of most Mac apps distributed outside the App Store. The project is active, with regular 2.x releases and 2.11 in beta. It saves us from implementing EdDSA verification for the feed and the update packages, replacing the running app through a separate installer, relaunching it, and showing the update window with its release notes. Its license is copied to `Contents/Resources/Licenses/Sparkle-LICENSE`.

System frameworks in use (no license to track): Foundation, SwiftUI, AppKit, ServiceManagement, Security, UserNotifications, Swift Testing (tests).

Code from Agent Burn (MIT) has been ported to read usage limits: the list of files and the license are in `THIRD_PARTY_NOTICES.md`. Nothing is copied from Agent Sessions.
