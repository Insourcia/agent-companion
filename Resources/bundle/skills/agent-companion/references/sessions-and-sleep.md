# Sessions, sleep and waking

The “Sessions” view lists the Claude Code sessions of every profile: live ones (a process runs), asleep ones (stopped
by Agent Companion, ready to resume) and older ones. `agco sessions` gives the same list; `agco search "<text>"`
searches prompts, replies and tool calls; `agco show <session>` details one session.

## A session waits for the user

A session waiting for a permission or an answer shows the orange hand in the menu bar and a number on “Sessions”.
The menu bar window lists them; a click brings their tab to the front. In the window, “Next waiting session”
(⇧⌘J) goes from one to the next.

## Actions on a session

From its context menu or its detail:

- “Go to tab”: brings a live session's tab to the front. When no tab shows it (a tab closed while its process kept
  running, `claude remote-control`), the session is stopped and resumed in a new tab, at the end of its turn if it is
  working; a notification says when it is done. “Resume in a new tab” resumes a stopped one;
  “Copy resume command” copies the command instead. The terminal used is set in Settings › “Terminal”.
- An opencode session open in a terminal is listed as live, and “Go to tab” reaches it. It has no “Sleep”: close it in its tab.
- “Sleep” and “Wake” (below). “Pin”: never put this session to sleep automatically; “Unpin” undoes it.
- “Ask this session…”: asks it a question without waking it up or disturbing it.
- “Send to a colleague…”: sends the session to a member of a team on a server, who can resume it on their Mac.
- “Open a room…”: makes several open sessions talk to each other.
- “Archive”: puts the session aside. It leaves the lists of open, asleep and stopped sessions and the iTerm2 panel, but
  keeps its transcript: “Archived” lists it, search finds it, and it resumes like any other. Using it again brings it
  back; “Unarchive” does too. An open session is put to sleep first; a busy one is left as it is.
- “Delete…”: moves the transcripts to the Trash and removes the session from the index. Put back in their folder, they
  bring it back. An opencode session is only removed from the index: opencode keeps its own copy.

Archive and Delete also work on several selected sessions; Delete skips the open ones.

From a terminal: `agco open <session>`, `agco sleep <session>`, `agco wake <session>`, `agco keep <session>`
(pin), `agco unkeep <session>`, `agco archive <session>…`, `agco unarchive <session>…`. `agco move <session> --to <profile>` copies a sleeping or stopped session to another profile.

## Sleep

Putting a session to sleep records how to resume it, then stops its process and the processes it started: it frees
their memory. Waking resumes it in a new terminal tab, with its conversation.

Settings › “Hibernation” › “Automatic sleep”:

- “Off”; “Observe”: logs what it would do, puts nothing to sleep; “On”.
- “When to put to sleep”: “Based on memory”, or “After a fixed delay” without activity.
- “Tighten the rules when memory runs low”.

Never put to sleep automatically: pinned or busy sessions, those with a running command, and those with a scheduled
wake-up that sleep would cancel (a recurring `CronCreate`, a `/loop`) or that is less than an hour away.
`agco hibernate` shows what a pass would do now; `agco hibernate --run` runs it. `agco recap` sums up the week:
sessions put to sleep, memory freed.

### Scheduled wake-ups

A session with a one-time wake-up (`CronCreate`, `recurring: false`) can sleep until then: Agent Companion reopens it
two minutes before the time, in its own tab when it is still there, and Claude Code runs the wake-up. Lists and the
session's sheet show the time; “Cancel wake-up” leaves the session asleep. `agco sleep` prints the time too.

A session whose tab the user closes (⌘W) with such a wake-up to come is kept the same way and reopened in a new tab. A
notification says so, with a button to leave it closed; Settings › Hibernation turns this off. It needs Agent Companion
running when the tab is closed: a Mac shut down with the session open is not covered. On `/exit`, Claude Code asks what to
do with the wake-up: `Move to background and exit` runs it in the background, `Exit and stop tasks` cancels it.

If the time has passed (Mac asleep, terminal closed), the session is reopened and gets the prompt with how late it is.
More than 6 hours late, the prompt is not run: a notification says so. A `/loop` without a fixed interval and a recurring
`CronCreate` are not covered: keep those sessions open.

## After a restart of the Mac

`agco restore` recreates the terminal tabs from before the restart and resumes their sessions; `--dry-run` shows the
plan first.

## Processes left behind

Closed sessions sometimes leave processes running (servers, watchers). Settings › “Leftover processes” and
`agco leftovers` list them and stop them, by hand or automatically.
