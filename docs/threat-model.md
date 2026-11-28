# Threat model

What Agent Companion's security assumes, what it covers, and what it knowingly leaves out. To report a vulnerability, see `SECURITY.md` at the root of the repository.

## What the app handles

- Claude Code transcripts, read from the profiles you follow. They hold code, paths, and sometimes secrets pasted into a session.
- Claude Code's token, read from the keychain to fetch usage limits.
- The keys you give it: LLM providers, Notion, the device token of the team space.
- The commands it runs for you: `claude --resume`, AppleScript sent to iTerm2 or Terminal, `git`, shared MCP servers.

## What is treated as hostile

The app treats the following as data, never as commands or instructions:

- The content of transcripts, session titles and session names. They end up in notifications, resume commands and terminal scripts, always quoted and without control characters.
- Anything that comes from a colleague or from the team server. The shared settings of a team kit cannot set a hook, a credential helper, an environment variable that redirects Claude Code or loads code, or an unbounded permission. That deny list covers the known cases. A plugin from the kit is installed only if the member chooses it. A team name is filtered before it enters a `CLAUDE.md`. A received file is marked as quarantined. A received repository is cloned only over `https`, `ssh` or `git@host:path`, and the subfolder of a received session cannot leave the repository.
- A web page open in your browser. It cannot talk to the bridge of shared MCP servers, which requires a header a page cannot produce.
- A bus message whose sender is not proven. The response remains a draft marked "unverified sender".

## On the Mac

Agent Companion trusts every program running under your macOS account. Such a program can already read your transcripts, your `~/.claude*` folders and your login keychain. The app does not try to defend against it. The consequences are listed below.

| Area | Detail |
|---|---|
| Daemon socket | `~/Library/Application Support/AgentCompanion/daemon.sock`, restricted to your account (mode 0600). The daemon does not check which program connects, and some methods start a binary: waking a session, opening a tab. |
| Keychain | Secrets are written there with `/usr/bin/security`. A program running as you can read them back without confirmation. Here the keychain protects no better than a 0600 file. |
| Local bus (optional) | The local `nats-server` listens on 127.0.0.1 without authentication. |
| Automatic bus answers (optional) | Their limits rely on values supplied by the sender, and the same copy of a session answers every correspondent. |
| Shared MCP servers (optional) | The bridge listens on 127.0.0.1. Each request proves the bridge key, kept in a 0600 file, and each response proves it back. Four points remain. The logs of a shared server go to every session that uses it. The fingerprint of a declaration ignores the working directory. The number of connections is not limited. A program that binds to the port before the daemon starts can receive the first message. |
| Declaring an MCP server | The declaration is passed as an argument to `claude mcp add-json`, visible in `ps` while the command runs, secrets included. That command reads neither standard input nor a file. |
| Updates | The feed and the packages come from the GitHub releases, and each one is checked against the EdDSA key built into the app before anything is extracted. Someone who controls the repository but not that key cannot cause a package to be installed. Someone with access to the key can, and the key is stored in the publisher's keychain. |
| Signature | The main executable carries the `disable-library-validation` entitlement, tied to signing with a local certificate. |
| Diagnostic | Recognized secrets are masked by rules, and the header of the file says what remains readable. Read it before you send it. |

## Reading usage limits

The app reads Claude Code's token from the keychain and calls an Anthropic usage endpoint that is not documented. The token only goes to Anthropic. Claude Code's [legal page](https://code.claude.com/docs/en/legal-and-compliance) forbids third-party tools from collecting these tokens, so the risk falls on your Claude account. Turn the reading off in Settings › Profiles, or with `agco quotas direct off`.

## In the team space

The team space assumes a curious server that may also be malicious. Members of a team trust each other to read what is exchanged there, and an admin is trusted to administer.

### What the protocol guarantees

- Content (session cards, messages, the kit, sent sessions, rooms) is end-to-end encrypted by the members' Macs. The server does not hold the key.
- The member registry is signed by devices and chained: each entry cites the previous one. Each Mac remembers the last head it saw and refuses a registry that is shorter or does not go through it.
- The key of an epoch is committed in the registry entry that opens it. A key that does not reproduce that commitment is refused.
- A Mac adopts a registry only if it signed the registry's creation, or if it holds an invitation code handed over outside the server. The invitation proof covers the device, its account and its two keys.
- The invitation link carries that code. It is sent by direct message, never through the server or the invitation email. The inviting Mac approves an answer on its own when the proof matches the code it holds: the proof shows the answering device holds the link and is signed in with the invited address. Whoever gets the link and also controls the invited mailbox (or the server) can join, so the link is for one person, one use, and expires after 7 days.
- Displayed names come from the signed registry, never from a server response.
- A message cannot be replayed. It signs an identifier and its time, and it is refused if it is already known or if its time is more than ten minutes away from the time of the stream.
- Removing a member opens a new epoch, with a new key the removed member does not receive.
- For remote connections, the app only accepts a server on `https://` and a NATS address on `tls://` or `wss://`. The device token never travels in plaintext.

### What it does not solve

- The server sees metadata: who is in which team, email addresses, who writes and when, and the size of the content.
- The server can stay silent: refuse to serve, delay, or drop a message. It can no longer lie about the registry or the keys without being noticed.
- A new Mac only knows the registry from the time it joins onward. The attestation covers the head at the time it was added.
- An admin is still an admin: they remove, add, publish the kit and describe the space.
- There is no per-message forward secrecy. A stolen epoch key opens the whole epoch, and the rotation at each removal bounds the damage.
- The bucket of session cards has no rollback guard. The server can serve an older card again if it is still valid and its author is still registered. Messages are protected against replay.
- A removed device, with the help of the server, can still insert content from an epoch it knew, dated before its removal, if the server backdates the stream as well. The guard bounds this to ten minutes before the last message the reader already received.
- A Mac whose clock is off by more than ten minutes has its messages refused by the others, and its registry entries refused by the server. The error says so.
- Non-ASCII email addresses are not accepted in the registry.
- The NATS token is the API token. A separate token with a narrower scope has not been built.
- A member device cannot create, modify or delete a stream, and cannot purge messages or cards. It can still purge objects (`envois`, `kit`), erase the published kit, delete another member's durable consumer, and create consumers until the quota runs out. An insider can therefore destroy and disrupt. They cannot read what is not meant for them or forge content, and the app only applies a kit signed by an admin.
- A failure to send a sign-in code is only visible in the server log: the response is the same whether the address is allowed or not.
- Invitations are capped: 20 per account per hour, 50 open per team, one notice per address per hour.

## In a peer-to-peer team

A team is either a team space (server) or peer-to-peer. A peer-to-peer team has no server: each member's Mac keeps a copy of the signed registry, and the Macs talk to each other through a node (`Contents/Helpers/agco-node`, libp2p) that the daemon starts and stops. The registry, the epoch keys and the envelopes are the same as in the team space.

### The relay

When two Macs cannot reach each other directly, their connection goes through a relay, `relay.agentcompanion.app` by default, which can be replaced in Settings › Team.

- The relay sees peer identifiers, IP addresses, the time and size of the traffic, and which Mac talks to which. It does not see the content: every connection is encrypted end to end between the two nodes (Noise or TLS 1.3), and the relay only passes bytes along.
- The relay is private. Only the machines on its list can hold a place on it and be reached through it. Anyone can open a circuit to a listed machine, so a Mac that arrives by link does not need to be listed.
- The relay can refuse to serve or cut a connection. It cannot join a team, read the registry or impersonate a member: a node only admits the peers of the registry, and a member is identified by its peer identifier, which is written in its signed registry entry.

### The invitation link

`agentcompanion://rejoindre` (also accepted as `agentcompanion://join`, which later versions will generate) carries the inviter's peer identifier, its relay addresses, an invitation identifier, a single-use secret, the expiry and the team name. It is sent by direct message.

- Whoever has the link can join, under the name of their choice. There is no mailbox to control as in the team space, so the link is the only proof. Send it to one person, over a channel you trust.
- The secret never travels on the network. The two nodes run SPAKE2 with it, and a relay or an onlooker that records the exchange learns nothing from it. A wrong secret cancels the invitation after three attempts.
- One use: the first Mac that arrives consumes the link, and a second arrival is refused. The link expires after 7 days by default (30 at most), and can be cancelled at any time. The inviting Mac enforces this on its side, whatever the link says.
- The arriving device must be the one on the channel: its registry entry must name the peer identifier that ran the exchange. The registry it receives must carry the attestation of that invitation, computed with its secret and covering the new device and its keys, otherwise it is refused.
- The inviting Mac shows the arrival with the chosen name and the name of the Mac. A member who should not be there is removed in one gesture, which opens a new epoch.
- While a link is open, the inviting node accepts connections from unknown peers. Those peers are only served the pairing protocol until they are admitted.
- Only an admin can invite, and the inviting Mac must be online when the link is used.

### What it does not solve yet

- A Mac learns about a new member only from the Mac that admitted it. Spreading the registry to the other members, and handing them the keys of a new epoch after a removal, come with the team bus.
- One device per person, and a name cannot be changed once chosen.
- The node is built from Go modules (`docs/dependencies.md`). One of them, go-yamux, is under MPL-2.0.

## What has not been done

- No independent audit. The security review of November 2026 was carried out by the authors.
- No Developer ID signature and no notarization. macOS cannot verify where the downloaded package comes from, so compare its SHA-256 checksum with the one published with the release.
