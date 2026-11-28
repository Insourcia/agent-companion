# Dependencies

Rule: permissive licenses only (MIT, Apache-2, BSD). Each dependency is justified here: its license, how active the project is, and what it saves us from writing.

| Dependency | Resolved version | License | Role |
|---|---|---|---|
| GRDB.swift | 7.12.0 | MIT | SQLite access: `DatabasePool` (daemon), read-only `DatabaseQueue` (app, CLI), migrations, WAL |
| swift-argument-parser | 1.8.2 | Apache-2.0 | `agco` CLI: subcommands, help |
| `nats`, `nats-server` | pinned in `scripts/versions.env` | Apache-2.0 | Local bus: bundled in `Contents/Helpers` when `scripts/fetch-nats.sh` has downloaded them, license in `Contents/Resources/Licenses` |
| go-libp2p (and its Go modules) | pinned in `node/go.mod` (go-libp2p 0.52.0) | MIT, Apache-2.0, BSD-2/3, ISC, and MPL-2.0 for go-yamux | Peer-to-peer node `Contents/Helpers/agco-node`: QUIC, TCP and WebSocket transports, mDNS, circuit v2 relay client, DCUtR hole punching. Every module license is copied to `Contents/Resources/Licenses/go-*-LICENSE` |
| ristretto255, golang.org/x/crypto | pinned in `node/go.mod` | BSD-3 | Node pairing: SPAKE2 over ristretto255, secretbox, HKDF |
| mnemonicode word list (Oren Tirosh) | list 0.7, 256 words copied into `node/internal/pairing/words.go` | MIT | English words of the eight-word pairing codes |
| Sparkle | 2.10.1 | MIT (third parties: bsdiff BSD-2, sais-lite MIT, ed25519 zlib) | Automatic updates: `Contents/Frameworks/Sparkle.framework`, without its XPC services (the app is not sandboxed). Its `generate_appcast` and `sign_update` tools sign the feed and the published packages |

The app bundle carries the licenses of everything it compiles or bundles, in `Contents/Resources/Licenses` (`scripts/build-app.sh`).

**Sparkle** is the update framework of most Mac apps distributed outside the App Store. The project is active, with regular 2.x releases and 2.11 in beta. It saves us from implementing EdDSA verification for the feed and the update packages, replacing the running app through a separate installer, relaunching it, and showing the update window with its release notes. Its license is copied to `Contents/Resources/Licenses/Sparkle-LICENSE`.

**go-libp2p** is the networking stack of IPFS and Filecoin, maintained by Protocol Labs and released several times a year. It saves us from writing NAT traversal (circuit relay v2 and DCUtR), encrypted and authenticated transports keyed by the peer ID, stream multiplexing and local discovery. The node is a separate Go binary started by the daemon, so none of it links into the Swift code. `scripts/build-app.sh` lists the modules compiled into the node with `go list -deps` and stops if one has no license file.

**go-yamux** (MPL-2.0) is the one exception to the permissive rule: libp2p needs it to multiplex streams over TCP and WebSocket (QUIC has its own). MPL-2.0 is file-level copyleft. We ship it unmodified, its license is in the bundle, and its source is the public module pinned in `node/go.sum`. Modifying it would mean publishing the modified files.

**mnemonicode** is a word list made to read binary data over the phone: 4 to 7 letters, no soundalikes, no offensive words, words known beyond English. The English pairing words are 256 of them, chosen so that a typo gives an unknown word rather than another valid one, and so that no word is a near-spelling of a French word (the joining Mac accepts both lists). It is data, not code: nothing to update. Its notice is in `THIRD_PARTY_NOTICES.md`.

System frameworks in use (no license to track): Foundation, SwiftUI, AppKit, ServiceManagement, Security, UserNotifications, Swift Testing (tests).

Code from Agent Burn (MIT) has been ported to read usage limits: the list of files and the license are in `THIRD_PARTY_NOTICES.md`. Nothing is copied from Agent Sessions.
