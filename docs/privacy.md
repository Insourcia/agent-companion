# Privacy

What Agent Companion reads, where it keeps it, and what leaves your Mac. The app does not require an account with its authors. On its own behalf, it contacts GitHub once a day to look for a new version, PostHog once a day with an anonymous usage count (published builds only, [turned off](#what-goes-over-the-network) in Settings › Daemon or with `agco analytics off`), and your team if you join one. Nothing taken from your sessions is ever sent to the authors.

## What the app reads

The app reads data only from the profiles you choose to follow (Settings › Profiles, or the setup assistant). A profile you do not follow is never read.

| What | Where | Why |
|---|---|---|
| Session transcripts | `~/.claude*/projects/**/*.jsonl` | List, search, titles, cost, session card |
| Registry of open sessions | `~/.claude*/sessions/` | Knowing which sessions are running |
| Signed-in account | `~/.claude.json`, `<profile>/.claude.json` | Identifier and email address of the account (`oauthAccount`), nothing else |
| Claude Code settings | `<profile>/settings.json` | Statusline, hooks, declared MCP servers |
| Processes | the macOS process table | Memory and activity of live sessions. For processes adopted by launchd: their command line and the variables Claude Code sets (`CLAUDECODE`, `CLAUDE_CODE_SESSION_ID`, `CLAUDE_PID`), to find what closed sessions left running |
| Terminal tabs | iTerm2 or Terminal, through AppleScript | Going to the tab of a session, only with your macOS authorization |
| opencode sessions | `~/.local/share/opencode/opencode.db`, read-only, if it exists | List, search, cost, resume command, open sessions |
| Claude Code's token | the macOS keychain | Reading usage limits, on by default. Turn it off in Settings › Profiles |

No transcript is modified, with one exception: when you move a session that went on separately in two profiles, its two copies are joined into one conversation. The originals are kept for up to 7 days in the app's folder.

## Where the app keeps what it derives

Everything stays on your Mac, in `~/Library/Application Support/AgentCompanion/`:

- the SQLite database: index of sessions and messages, titles and summaries, usage readings, accounts seen in each folder, and the processes left by closed sessions that it stopped (name, short command line, memory freed, kept 14 days), and when sessions were put to sleep and woken up (with the memory freed, kept 14 days, for the weekly recap)
- the logs of the daemon and of the app
- the keys for LLM providers, destinations and the team space, and OAuth tokens received as account loans, which are in the keychain, never in the database or in a file. Account-loan metadata contains the lender, recipient and profile names, never the token.

Deleting that folder erases everything the app produced. Your Claude Code folders do not depend on it.

## What the app writes to a profile on its own

Two skills in the `skills` folder of each followed profile: `agent-companion`, so that a session can explain the app, and `open-items`. They are updated with the app. Settings › Profiles turns this off and removes them.

## What the app writes elsewhere, and only when you ask

| Action | File |
|---|---|
| Statusline relay for usage limits | `<profile>/settings.json` (a backup copy is kept) |
| Hooks editor | `<profile>/settings.json` (a `settings.json.agt-bak` copy before the first write) |
| Adding an account, sharing configuration | a new `~/.claude-<name>` folder, with links to the shared configuration |
| `claude` shell function | a marked block in `~/.zshrc` or `~/.bashrc`, rewritten in place when an update of the app changes it, removed in one click |
| `agco` command | a link in `~/.local/bin` |
| Deleting a session | the transcript goes to the macOS Trash |
| Sending to Obsidian | a note in the vault you chose |

## What goes over the network

Usage readings go to Anthropic as soon as you follow a profile, the update check goes to GitHub, and an anonymous daily count of use goes to PostHog. Everything else leaves only if you turn it on:

| Setting | Recipient | What is sent |
|---|---|---|
| LLM engine (titles, logs, analyses) | The provider you chose: `claude -p` (your Claude subscription), the Anthropic API, OpenRouter, or an OpenAI-compatible server (local or remote) | Excerpts of the session being analyzed. Background tasks are off by default, and an on-demand analysis is only sent when you click |
| Opening the 5-hour window (Quotas, off by default) | Anthropic, through `claude -p` with your subscription | One word ("ok") after each reset of the window. Nothing about your sessions |
| Search by the model | The same provider | Your question, the list of project folders, then the card (title, summary, first and last prompt) and three excerpts from each of about thirty candidate sessions. Only when you ask the model a question (the "Model" mode of the session search, `agco search --nl`) |
| Notion destination | The Notion API | Title, summary, log and open points of the session you send |
| Webhook (off by default) | The URL you enter in Settings › Integrations | Signed JSON events: session, project folder name, profile, states, quota numbers, bus sender name, failed task kind. Session titles only if you choose the `titles` level. Never prompts, messages or transcripts. Details in `docs/integrations.md` |
| ntfy (off by default) | The ntfy topic you enter in Settings › Integrations | The notifications this Mac shows, for the kinds you choose, in full or as one generic line. Details in `docs/integrations.md` |
| Update check (on by default) | GitHub, which hosts the releases | The app requests the update feed once a day, then downloads the package when you accept a new version. GitHub sees your IP address and the app's version. Turn the daily check off in Settings › Updates |
| Usage readings (on by default) | Anthropic's usage endpoint, with Claude Code's token | Nothing but the usage request. Claude Code's legal page forbids third-party tools from collecting these tokens: turn it off in Settings › Profiles |
| Anonymous usage statistics (on by default, published builds only) | PostHog, EU region (`eu.i.posthog.com`), in a project used only for this | Once a day, one `daily_active` event: a random identifier created on this Mac, app version and build, macOS version, processor type, interface language, number of followed profiles, rounded number of sessions active this week (0, 1-5, 6-20, 21-100, 100+), whether a bus is on and its rounded message count, whether sessions were moved between profiles this week. Never a name, email, path, project, session title or content. The IP address is not stored. `agco analytics` shows what would be sent; Settings › Daemon turns it off |
| Team bus | The NATS server declared in `~/.agent-bus` | The messages you send on the bus |
| Team space | The server your team hosts | Your email address, the name and public keys of your Mac, then content that is end-to-end encrypted by the members' Macs: session cards, messages, the kit, sessions you send to a colleague, rooms. The server cannot read it. It sees who is in which team, who writes, when and how much |
| Share my quotas (Team, peer to peer, off by default) | The Macs of the team's members, through the peer-to-peer node and its relay | For each Claude account read on this Mac: profile name, plan, percentage used of each window (5 hours, week, per model) and reset times. Never the account's email, sessions, projects or costs. Encrypted with the team key and signed by your Mac: the relay sees only its size. Turning it off sends a withdrawal |
| Lend account access (Team, peer to peer, only on explicit request) | Only the selected Mac, through the peer-to-peer node and its relay | A Claude Code OAuth setup token and the profile's public account metadata. The token is encrypted for that one Mac with a single-use key, never with the team key, and is stored only in the recipient's Keychain. It lets the recipient use the subscription without a quota cap. Removing a local profile does not revoke it with Anthropic. Anthropic's Consumer Terms forbid sharing an account: the app says so before the loan, and the risk falls on the lender's account |
| Session cards (Team) | The team space, or the declared bus | For each session in a team repository: repository, branch, title, a two-sentence redacted summary, changed files, ticket, state. Never the transcript |

The statusline relay does not leave your Mac: Claude Code passes the limits to its statusline, which forwards them to the daemon over a local socket.

## Diagnostic

Settings › Daemon › "Export a diagnostic…" (or `agco daemon diagnostic`) writes a text file you can read before you send it. It holds versions, the state of profiles and settings, and the end of the logs, with no transcript, token or email address: paths reduced to `~`, secrets masked, long values summarized.
