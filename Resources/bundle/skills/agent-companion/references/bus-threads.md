# Bus threads

The bus carries messages between Claude Code sessions: between sessions of colleagues in a team, and between sessions
of this Mac. A message is addressed to a person (their name in the team) or to `all`. The messages exchanged with one
correspondent about one subject form a **thread**, named by an identifier such as `#0f266749`.

A thread is **followed** by one session of this Mac: the one that replied, the one the user gave it to, or the one
chosen when the first message arrived (by its title and folder). That session receives the thread's messages.

## The “Bus threads” view

- The bus picker at the top.
- The list: a dot, bold text and “Waiting for your reply” when a message addressed to the user waits for a reply (see
  below). Unread messages carry no mark: the sessions read them. `agco bus threads --unread` still lists them.
- In a thread:
  - “Give to…” makes another open session follow the thread; “New session…” starts one in a folder the user picks,
    with the thread's messages in its first prompt;
  - “Go to session” brings the following session's tab to the front. When no tab shows it (a session started with
    `claude remote-control`, a tab closed while its process kept running), the session is stopped and resumed in a
    new tab, at the end of its turn if it is working;
  - “Close without replying” (see below); the reply field at the bottom sends from the app.

## The blue bubble: a reply is due

The menu bar bubble and the number on “Bus threads” in the sidebar count the threads where a message addressed to the
user waits for a reply and no session picked it up. In the list, the same bubble marks these threads, and only them.
A message that calls for no reply (`[info]`, sent with `--info`) never lights it. Reading the thread does not remove
it. Three things do:

- a session of this Mac receives the message in one of its turns (team channels): that session deals with it. If
  the message goes back to its queue because the model never got it, the thread waits again;
- a reply in the thread, from the app or from any session of this Mac;
- “Close without replying” in that thread, when no reply is needed. “Reopen” undoes it. A new message brings the
  thread back.

The number in the menu bar window opens these threads one after the other. Broadcasts to `all` never wait for a reply.

## A woken session waits for the user

A message that wakes an idle session (not `[info]`) comes with the rule that the session may not reply on the bus
itself. So at the end of that turn the session shows “%@ is waiting for your reply”: it joins the sessions
waiting for the user in the menu bar window, with a notification that quotes what the session made of the message.
It stays so after further automatic turns, and goes when the user types in the session, or when a reply goes out in
that thread (from the app or from any session).

## From a terminal or a session

- `agco bus status`: buses and their connection. `agco bus use <bus>` picks the one `agco bus` uses when several are
  active. `--bus` takes the identifier or the name the app shows.
- `agco bus threads`: from a session, the threads it takes part in; `--all` for every thread of this Mac. A thread
  waiting for a reply says so.
- `agco bus show <thread>`: the messages of a thread.
- `agco bus where <thread>`: which session handles a thread, when the user asks where a conversation went.
- `agco bus send <name> "<text>" --thread <thread>`: replies in an existing thread. Without `--thread`, the message
  starts a thread, unless the recipient waits for the user's reply in a thread: then nothing is sent and the output
  names that thread. A reply to a colleague goes in their thread (`--thread`). An identifier that does not exist is
  refused; `--new-thread` opens a new thread on purpose. The output lists the recipient's other threads still waiting
  for the user's reply. `--info` sends a message that calls
  for no reply. A member can be named by the start of their name when no other member's name starts the same way.
- `agco bus go <thread>`: opens the session that follows the thread; `agco bus hand <thread> <session>` gives the
  thread to another session.
- `agco bus read <thread>`: marks a thread read.

A session that does not follow a thread should not reply in it: `agco bus send <name> "<text>" --thread <thread>`
refuses and names the session that follows it. Reply from that session (`agco bus go <thread>`), send on its behalf
with `--session <session>`, or take the thread over with `--take`. Which of the three is the user's call: ask, and never send
in a new thread to get around the refusal (the colleague would get the message twice, once outside their thread).

## Automatic replies

`agco bus auto <session> draft` makes the session following a thread draft a reply to each new message, for the user
to send; `direct` sends it without asking (within a daily cost cap per sender, `--cap`); `off` stops. The thread view
shows the draft above the reply field.
