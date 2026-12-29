# Teams

A team links the Macs of colleagues. Through it, their sessions exchange bus messages (references/bus-threads.md) and
colleagues can share their quotas; on a team server, rooms and session sends go through it too. Everything is
encrypted by the Macs: a relay or a server sees who writes, when and how much, never the content.

Two kinds of team:

- **Peer to peer**, “No server (peer to peer)”: Mac to Mac, nothing to deploy. A message to a Mac that is asleep waits
  on the sender's Mac and leaves when the other is back. Sending a session and the team kit do not work in peer to
  peer yet.
- **On a team server**, “On a team server”: a server the company deploys; joining asks for a code sent by email.

Everything starts in Settings › “Team”.

## Create a team

“Join or create a team…”, then choose where it lives. Peer to peer only asks for the team's name and the user's
name, then “Create team”.

## Invite a colleague

In the team's “Members” section, “Invite a colleague”: in peer to peer, who the link is for is only a reminder; on a
server, it is their email address. “Create link” shows the invitation link once: send it to the colleague by message.
The link expires; the date shows under the invitation.

## Join a team

1. Settings › “Team” › “Join or create a team…”, paste the whole invitation link. Clicking a link that starts with
   `agentcompanion://` opens the app with the link already filled in.
2. Choose the name colleagues will see.
3. On a team server, enter the code received by email.
4. “Join the team”. Approval comes on its own from the inviter's Mac, usually within a minute. In peer to peer the
   inviter's Mac must be awake: this Mac reaches it directly or through a relay.

“This link has expired. Ask whoever invited you for a new one.”, “link already used, cancelled or expired” and
“unknown or expired invitation” all mean the same: the inviter creates a new link (“Invite a colleague”).

## Afterwards

- “Members” lists the colleagues and their Macs. Another Mac of the same person is added with its own link.
- “Share my quotas”: colleagues see what is left on this Mac's accounts (references/quotas.md).
- “Lend account access…”: creates an OAuth setup token for one colleague's Mac. They can use the subscription from
  their own sessions, with no quota cap. The token goes only to that Mac, encrypted for its device key, and is stored in
  its Keychain. Received loans appear under “Account loans”. Sessions started by the app or by the installed `claude`
  shell function get the token from the Keychain; calling the real Claude binary directly bypasses this injection.
  Removing a borrowed profile deletes its local token and moves its folder to the Trash; it does not revoke the token
  with Anthropic. Anthropic's Consumer Terms (Free, Pro and Max) forbid sharing an account, and it can suspend or close
  the lent one: say so whenever a user asks about lending, before giving the steps.
- “Relays”: in peer to peer, when two Macs cannot reach each other directly, a relay address (one per line). Every
  member then needs the same relay.
- “Leave this team” removes it from this Mac.
- `agco bus status` shows whether the team's bus is connected; `agco quotas team` the shared quotas.
