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

### The registry between members

Each member keeps the whole registry and pushes its copy to every other member: when two Macs connect, and whenever the registry changes. A copy is checked in full before it is kept: it must replay entry by entry from the creation this Mac pinned when it joined, every entry signed by a device that was a member, and every admin operation signed by an admin at that point of the chain. A copy that does not replay is dropped. A member cannot remove someone, invite or promote anyone unless it is an admin, and no Mac accepts a registry that is shorter than the one it already has.

The copy also carries the epoch keys, each one sealed for a single device (HPKE, bound to the team, the epoch and the device). Only that device can open it, and it keeps a key only if the registry commits to it. Any member relays these envelopes, so a Mac that was asleep during a removal gets the new key from whoever it meets first. A relayed envelope that does not open to the committed key is ignored.

### Several admins

The registry lists its admins. Any admin can invite, remove a member, rotate the key, and make another member an admin or take the role back. The registry never accepts an entry that would leave the team without an admin.

Two admins can write at the same time, each on the same head: the registry then has two branches. Every Mac applies the same rule, so they all keep the same branch:

1. If one chain contains the other, the longer one is kept.
2. Otherwise, after the entries they share, a branch that contains an entry signed by a device the other branch removes loses. A removed admin cannot cancel the removal by writing on an older head.
3. If both branches remove an author of the other (two admins removing each other), the branch whose first divergent entry was signed by the senior admin wins: the account that became admin first in the shared chain. Neither a date nor a hash decides here, since the author of a branch chooses both.
4. Otherwise the branch that reaches the higher epoch wins. A removal or a rotation beats an addition or a role change: when in doubt, the team closes rather than opens.
5. Otherwise the branch whose first divergent entry has the lower SHA-256 hash wins.

The admin whose entries lost signs them again on top of the kept branch, when they still apply (an arrival, a removal, a role change, a rotation). One that no longer applies, such as letting in a person the other admin removed, is dropped. Both cases are shown to the admins as a conflict. Messages sealed under the key of a losing epoch cannot be read by the Macs that kept the other branch.

### Messages between members

Bus messages are sealed on the sending Mac exactly as in the team space: a broadcast under the epoch key, a direct message with a single-use key enveloped for the recipient's Macs and the sender's own. The node carries them in a libp2p stream (`/agco/team/1`), already encrypted between the two nodes, and never reads them.

- **Send queue.** A message for a Mac that is offline waits on the sender's Mac, on disk, and leaves when that Mac is back online (it reconnects to the relay, or the two Macs meet). The receiving node writes it to disk before it acknowledges it, and the sender keeps it until then. It gives up after 14 days and tells the user. This is the limit of having no server: a message only arrives when the sender's Mac and the recipient's are awake at the same time.
- **Membership on both sides.** A node only queues a message for a peer listed in that team, only opens a stream to such a peer, and only accepts one from such a peer, checked again for every message. A removed member's Mac gets nothing more, and its messages are refused, even before its daemon learns it was removed. Messages already queued for it are dropped.
- **Replay.** A message carries an identifier and a time, both signed. A Mac refuses an identifier it already received and a time in the future or older than the longest a queue keeps a message. Another member cannot hand over again someone else's old message.
- **What a removed member keeps.** The epoch keys it had, so the messages of those epochs, which it already received. Not the key of the epoch opened by its removal.
- **What the node accepts from others.** While an invitation link is open, the node lets unknown peers connect. They are only served the pairing protocol: the team protocol checks membership first, ping is off, and identify and hole punching carry no team data. Once no link is open, the node drops their connections.

### What it does not solve yet

- Files and sessions (sends), same-topic cards and the kit still go through the team space only.
- A removed member's Mac is not told it was removed: it notices when it meets a member who still has it, or never.
- A member can relay a forged envelope for someone else. The recipient ignores it, since it does not open to the committed key, and still gets the real one from the admin who opened the epoch, but the other members may keep relaying the forged one instead of the real one.
- One device per person, and a name cannot be changed once chosen.
- No Mac keeps copies for others yet: a team with every Mac asleep but one cannot pass messages around it.
- The node is built from Go modules (`docs/dependencies.md`). One of them, go-yamux, is under MPL-2.0.

## What has not been done

- No independent audit. The security review of November 2026 was carried out by the authors.
- No Developer ID signature and no notarization. macOS cannot verify where the downloaded package comes from, so compare its SHA-256 checksum with the one published with the release.
