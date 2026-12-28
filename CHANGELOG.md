# Changelog

Newest first.

## Unreleased

### Added

- macOS: sessions that crash come back by themselves. The wrapper keeps a hidden ledger in `~/.claude-profiles/run/ledger`, one
  file per chat started in a terminal, saying how it ended. The app reopens a chat that crashed or that a shutdown or Mac crash cut
  off, once, on its account and in its folder. A window you close, `/exit` or Stop is left alone. Turn it off with "Reopen crashed
  sessions" in the window. The app now opens at login, so chats come back after a restart; "Open at login" turns that off.
- macOS: a chat Claude Code saved no history for stays in the list, marked "Not saved", instead of vanishing when it ends. Reopen
  starts a new chat in its folder, because there is nothing to resume.

- Every chat gets a name. Claude Code's own name or your `/rename` is used first. For chats Claude Code left untitled, the app asks
  Haiku on that chat's own account for a short name, from a short excerpt. Until then, a chat shows its project folder.
- A note in a chat's pane when Claude Code hasn't saved its history file yet, as with chats started fresh in newer versions, instead
  of empty sections.
- An Outputs section under each chat's cost, closed by default: pages it published, pull requests, files it wrote and files it sent
  you. Each kind shows three items until you press "Show all", and a file opens in Finder.
- Terminal windows are titled "Profile · chat name", so you can tell which window runs which chat.

### Fixed

- Running chats were no longer detected, because Claude Code stopped writing `sessions/<pid>.json`. The wrapper now records each chat
  it starts, with an ID it chooses, and the app also uses the names of Claude Code's `.key` files, never their contents. Safety checks
  see running chats again.

- macOS: the window's session list shows each session's model and effort level. Selecting a session opens a pane with every model or
  effort switch made in it, with times and reply counts. Read from the transcript, so nothing extra is recorded.
- macOS: a summary of what each session worked on, in the pane and as a tooltip on its title: Claude Code's own recap, the files it changed
  and any pull requests.
- macOS: the API-equivalent cost of each session, in the list and per model in the pane, as Claude Code calculates it, including subagents' models.

## 0.1.0 (2026-11-13)

### Added

- New Terminal asks which folder to start in.
- A Guide button with a short manual, in the panel and the window.
- A menu-bar icon that takes the default profile's colour, and a new app icon.
- Contributor documentation, issue and pull request templates, and CI.
- `scripts/make-release.sh`, which packs a universal app for download. It keeps the builder's home folder and username out of the binaries.
- The start of a Windows version in `windows/`: `cpm` and the `claude` and `claude-as` wrappers.
- CI on Windows, and line-ending rules so both platforms can work on the same files.

### Fixed

- Two backups made in the same millisecond could share a folder, so the second replaced the first.
- A command's output could come back empty when the computer was busy, on macOS and Windows.

## First working version

- Profiles with separate logins, a default, and the `claude` and `claude-as` shell wrappers.
- The `cpm` command.
- A menu-bar app and window: sessions, sign-in, Doctor.
- Copy setup, with preview, masked secrets, backups and Restore.
- Removing a profile, and uninstalling.
