# Updates

A published copy of the app updates itself: Agent Companion › “Check for Updates…”, and Settings › “Updates”:
“Installed version”, “Check every day”, “Download and install without asking”, “Check Now”, “Last check”, and
“Server”, the address new versions come from. Every version is signed: the app refuses a package whose signature does
not match. After an update, the app relaunches and restarts the daemon.

## “Check for Updates…” is greyed out

Settings › “Updates” tells which case applies:

- **“No team space connected”**: this copy does not know where new versions are published. Copies older than 0.5.10
  learned it only from a team server, not from a peer-to-peer team. Install the current version once by hand
  (below); it then updates itself.
- **“Server” shows an address**: an update is probably downloaded and waits to be installed. Quit the app and open
  it again.
- **“Updates” says “through scripts/build-app.sh”**: a copy built from the source code. It updates with `git pull`
  then `scripts/build-app.sh`, not through the menu.

## Installing by hand

- With Homebrew, when the app was installed with it: `brew upgrade --cask insourcia/tap/agent-companion`.
- Otherwise: download the zip of the latest release from https://github.com/Insourcia/agent-companion/releases and
  replace the app in /Applications.

`agco daemon status` gives the version of the daemon that runs, to check that the update went through.
