---
name: agent-companion
description: How to use Agent Companion, the macOS companion app for Claude Code and its `agco` command line, which follow Claude Code sessions across accounts. Use when the user asks how to do something in Agent Companion or with agco, what an icon, badge or view of the app means, or needs to explain the app to someone. Covers Claude accounts and profiles, quotas and pace, bus threads between sessions and colleagues, teams, sleeping sessions and updates.
---

<!-- Maintainers: text in curly quotes is a label of the app, and every `agco …` in backticks is a command. A test
checks both against the app (BundledSkillTests): a renamed label or command fails the build. -->

# Agent Companion

Agent Companion follows every Claude Code session on this Mac, across all Claude accounts. It has three parts:

- **The app**: a window and a menu bar icon. Settings open with ⌘, from the app menu.
- **The daemon** (`agcod`): runs in the background, indexes sessions, reads quotas, carries bus messages. The app and
  the command line are two front ends to it.
- **The command line** `agco`: the same features from a terminal, or from a Claude Code session.

## How to answer

- Answer in the user's language. The labels below are the app's English ones. When the app runs in French, find the
  label shown on screen as a key in
  `/Applications/Agent Companion.app/Contents/Resources/fr.lproj/Localizable.strings`.
- For the exact syntax of a command, run `agco <command> --help` instead of writing it from memory. Commands nest:
  `agco profiles rule add --help`.
- Look at the actual state before explaining: `agco profiles list`, `agco quotas`, `agco bus status`,
  `agco daemon status`.
- Never send a bus message, an invitation or anything else that leaves this Mac without the user's go.

## Map of the app

Window sidebar, ⌘1 to ⌘6: “Sessions”, “Bus threads”, “Quotas”, “Performance”, “Rooms”, “Tools”.

Settings panes: “Appearance”, “Profiles”, “Hibernation”, “Leftover processes”, “Terminal”, “Notifications”,
“LLM engine”, “Projects”, “Integrations”, “Team”, “Daemon”, “Updates”.

Menu bar icon, from left to right:

- an orange hand with a number: sessions waiting for the user (a permission or a question);
- a flame and a time left (m:ss): the prompt cache of an open session that is not working, waiting for the user or
  done with its turn, is about to expire: the last 2 minutes of a 5-minute cache, the last 10 of a 1-hour one, red in
  the last 30 seconds. A message before then reads the context from the cache instead of writing it all again. For
  an idle session above 200,000 tokens the count ends 6 minutes earlier, when Claude Code compacts the conversation
  (`idleCompaction` setting); once compacted, no count is shown. The sessions list shows a countdown for the same
  sessions. Options › “Menu bar” › “Prompt cache countdown” turns it off;
- a blue bubble: at least one bus thread waits for the user's reply (see references/bus-threads.md);
- one or two percentages, each after a dot: what is left of the week for a profile. Green dot: ahead of a steady
  pace until the reset; red: behind; grey: the reading is more than an hour old.

With nothing to show, the icon is a lantern. A click opens a window with the waiting sessions, the session whose
cache is about to expire, the quotas and the live sessions.

## Open items

The “Overview” of a session lists its “Open items”: what is left to do, written by a model from the conversation and
rewritten as it goes on (it needs an engine in Settings › “LLM engine”). To have a session work through its own list,
click “Work through these” next to the list (the session starts as soon as it is at rest, and is reopened if it was
closed), or type `/open-items` in it: `/open-items list` only shows where they stand, and `/open-items` followed by which
ones handles only those. In iTerm2, the side panel shows the list of the session in the current tab under “To do here”:
tick an item there, or start the work. From a terminal: `agco point <session> list`, `agco point <session> add "call Paul"`, `agco point <session> done --id 12`.

## Topics

| The user asks about | Read |
|---|---|
| Two Claude accounts, profiles, which account a new session uses | references/accounts-and-profiles.md |
| Quotas, the percentages, "pts ahead / behind", colleagues' quotas | references/quotas.md |
| Messages between sessions or with colleagues, the bubble, threads | references/bus-threads.md |
| Joining or creating a team, inviting a colleague | references/teams.md |
| Finding, resuming, putting to sleep or waking sessions | references/sessions-and-sleep.md |
| Updating the app, “Check for Updates…” greyed out | references/updates.md |

Other features have their own help: rooms (`agco room --help`), sending a session to a colleague
(`agco send --help`), exports to Obsidian or Notion (`agco export --help`), costs (`agco costs --help`).
