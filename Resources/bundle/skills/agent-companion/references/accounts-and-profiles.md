# Accounts and profiles

A **profile** is one Claude Code configuration folder: `~/.claude`, `~/.claude-work`… Each folder keeps the sign-in
of one Claude account. Agent Companion reads the sessions and quotas of every profile.

## Two accounts: one folder each

Signing in and out (`/login`) with two accounts in the same folder makes one profile whose account keeps changing:
quotas and sessions of both accounts get mixed. The fix is a second folder for the second account. Nothing is moved:
the account signed in now stays in its folder with its sessions.

In the app:

1. Stay signed in with the usual account.
2. Settings › “Profiles” › “Add a Claude account…”. Pick a name: `work` creates `~/.claude-work`. Choose the profile
   to share the configuration from: skills, agents, commands, CLAUDE.md and project memory are linked, settings.json
   is copied, missing MCP servers are added. Nothing is overwritten.
3. A terminal tab opens on the new folder: sign in there with the other account. That is the last `/login`; each
   account then stays signed in.

From a terminal: `agco profiles add work --share-from <profile>`, where `<profile>` comes from `agco profiles list`.

When the app sees one folder switch accounts, it offers the same thing on its own: “Keep both accounts signed in”,
then “Create the folder and sign in”, or “Don't ask again for this folder”.

Sharing the configuration later, between two existing profiles: `agco profiles share <from> <to>`. It links what is
missing and leaves alone what differs on both sides.

## Which profile a new session uses

`claude` typed in a terminal starts on its default folder unless the shell function is installed:

- `agco shell install`, then open a new terminal. From then on `claude` asks the app which profile to use, and
  `claude --account <name>` starts on the one named. `agco shell status` tells whether it is installed. The same
  switch is in Settings › “Profiles”.

The choice, in order: an account named on the command line, the profile of the session being resumed, the pinned
profile, a folder rule, otherwise the profile with the most headroom on its quotas.

- “Right now, I use” (top of “Quotas”, menu bar window, Settings › Profiles) sets the account, model and effort of new
  sessions and, with “Also for resumed sessions”, of the ones Agent Companion resumes: the session is copied to that
  account first if needed. A session whose prompt cache is still warm keeps its account and model, unless its account is
  at its limit. “Always keep its own account and model” on a session leaves it out, “Resume as it was” does it once.
  `agco use` shows the choice, `agco use --account <profile> --model opus --effort low` sets it (`auto` undoes one),
  `--no-resumed` limits it to new sessions, `--keep <session>` leaves one out, `agco wake <session> --as-is` once.
  A `claude --resume` typed by hand is not covered.
- Pin a profile for every new session: `agco profiles pin <profile>`; back to automatic: `agco profiles pin --auto`.
  In the app: Settings › “Profiles” › “Profile used”.
- Folder rule, for a project that must always use one account:
  `agco profiles rule add <folder> <profile>` (the folder first, then the profile); `agco profiles rules` lists them.
- See what would be chosen, without starting anything: `agco profiles pick`.
