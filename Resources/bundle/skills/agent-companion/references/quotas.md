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
reset" (orange), "Runs out Fri 10:19" (red). Its tooltip gives the margin and the gap to a steady pace ("+3 pts ahead", "−5 pts behind"). The menu bar dot is grey
when the reading is more than an hour old. Readings are kept 120 days.

The chart in the “Quotas” view projects the curve to the reset from the rhythm of past days. The dollar amounts are
usage at API prices, not the subscription bill.

## The menu bar

The menu bar window's “Options” menu › “Menu bar” chooses what the icon shows: “Automatic (one profile per account)”,
“Icon only”, or one or two profiles; with two, “Swap the order” swaps their lines.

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
