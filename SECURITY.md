# Security

## Reporting a vulnerability

Please do not open a public issue. Use GitHub's private vulnerability reporting: the **Security** tab of the repository, then **Report a vulnerability**. Only the maintainers can see the report.

What helps us handle it:

- the app version (Settings › Daemon, or `agco daemon status`) and the macOS version
- what an attacker must already have: a program running as you, an account on the team server, the server itself, an open web page
- the steps to reproduce, with made-up data
- what the vulnerability lets someone read, write or run.

Do not attach a transcript, a token or an account file. The app's diagnostic (`agco daemon diagnostic`) masks the secrets it recognizes: read it before you send it.

The project is maintained by a small team with no on-call rotation. You get an acknowledgment, followed by our assessment and the planned fix. We agree with you on disclosure, and you are credited in the release notes if you wish.

## Supported versions

Only the latest release receives fixes. The team space server (`server/agco-comptes`, `deploy/`) follows the same rule: update the image along with the app.

## Scope

The threat model is in `docs/threat-model.md`. It says what the app treats as hostile, and what it knowingly leaves out.

In scope:

- transcript content, a session title or a bus message that becomes a command or an instruction
- a colleague or a team server that gets a program started, reads what is not meant for them, or impersonates another member
- a web page that reaches the daemon or the bridge of shared MCP servers
- a secret written to the database, a log or the diagnostic
- a privilege escalation, or a write outside the folders listed in `docs/privacy.md`.

Out of scope, because it is a stated limit:

- what a program already running under your macOS account can do
- the metadata the team server can see, and its ability to withhold delivery
- the absence of a Developer ID signature and of notarization.

If you are not sure whether something is in scope, report it anyway.
