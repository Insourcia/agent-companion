# Quotas

Claude subscriptions have limits per window: a 5-hour window, a weekly window, and weekly windows for some models
(shown as “Week” followed by the model name). Agent Companion shows what is **left** in each window, not what was used.
`agco quotas` prints the latest readings of every profile.

## Where the readings come from

The daemon reads each profile's quotas regularly, and Claude Code's replies refresh them. A profile with no reading
yet gets one with Claude Code's next reply in that profile. Settings › “Profiles” › “Direct reading with Claude
Code's token” reads them more often (`agco quotas direct on`).

## Verdict: "Lasts until reset", "Tight", "Runs out"

The badge next to a window, the card headline and the menu bar dot give the same verdict. The weekly projection
extends the hour-by-hour rhythm of the last 14 days to the reset. Its error is about 6 to 10 points depending on the
time left (measured on 14 past weeks), so a projection within that margin of 100% is "Tight" (orange) rather than
"Lasts" (green) or "Runs out" (red). The daemon records one projection an hour; once three weeks are over for a
profile, the margin comes from that profile's own measured error. The 5 h window keeps a plain verdict. The badge says it
in one phrase coloured like the verdict: "~15% left at reset" (green), "Might run out Fri 10:19" or "Just enough: ~5% at
reset" (orange), "Runs out Fri 10:19" (red). Its tooltip gives the margin and the gap to a steady pace ("+3 pts ahead", "−5 pts behind"). Readings are kept 120 days.

A reading more than an hour old gets no verdict, because the account may have been used since from another Mac. The
menu bar dot and the figures turn grey, and the card says “Old reading.” with the date of the reading and why no newer
one came, usually a token that Claude Code renews at its next call in that profile. A limit already used up keeps its
verdict until its reset.

The chart in the “Quotas” view projects the curve to the reset from the rhythm of past days. The dollar amounts are
usage at API prices, not the subscription bill.

## The menu bar

The menu bar window's “Options” menu › “Menu bar” chooses what the icon shows: “Automatic (one profile per account)”,
“Icon only”, or one or two profiles; with two, “Swap the order” swaps their lines.

## Sparing a quota: lower the effort

“Effort…” on a profile's card in the “Quotas” view, or “Lower the effort…” on a session close to its limit, lists the
open sessions with their effort, the highest first. The chosen level goes through each session's `/effort` slider in
its iTerm tab: nothing restarts, the prompt cache is kept on recent models, and the profile's default stays the same.
“Also for the turns in progress” sends them `Continue.`, because a turn otherwise ends on the old effort. An unsent
draft is kept. “Put their effort back” restores the levels, and a notification offers it once the quota has reset.
A session closed then resumed starts again on the profile's default.

`agco effort` lists the efforts, `agco effort low --all` (or sessions, `--profile`, `--now`) lowers them,
`agco effort --restore` puts them back.

## Opening the 5-hour window

The 5-hour window starts with the first message sent after a reset. On a profile's card, “Open the 5-hour window as soon
as it is free” sends one word to Haiku after each reset when the user has not written first. It is off by default, shown
only for accounts that have this window, and leaves no session. It works at night too while the Mac is awake, and sends
nothing once 95% of the week is used. The line counts the windows opened, those used, and the time gained (between the
automatic opening and the first message in it). `agco quotas open-window on --profile <profile>` does the same.

## When an account runs out

In Settings › “Profiles”:

- “Notify me when a used-up account is available again”;
- “Resume sessions stopped by a limit when it resets”: a session a limit stopped mid-task is asked to continue after
  the reset.

New sessions go to the profile with the most headroom unless a profile is pinned (references/accounts-and-profiles.md).

## Colleagues' quotas

In a peer-to-peer team, colleagues can share what is left on their accounts. They show in the “Quotas” view under
“Team quotas”, with the same pace badge, and with `agco quotas team`. A dot next to the time of their last update
turns orange after two hours without news: their Mac is probably asleep or offline.

To share yours: Settings › “Team” › “Share my quotas”. Only what is left, the reset times and the plan are shared.

## Inside Claude Code

`agco quotas statusline --profile <profile> --install` adds a status line to Claude Code in that profile, showing what
is left. `--uninstall` removes it.
