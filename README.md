# claude-trafficlight

macOS menu bar traffic lights for your Claude Code sessions. See at a glance
which sessions are working, which are blocked on you, and which are done --
and jump straight to the right Ghostty tab.

![claude-trafficlight demo](demo.gif)

The menu bar shows colored dots with counts:

- green: Claude is working
- yellow: Claude is blocked on a decision (permission prompt, question, plan
  approval) -- act now to unblock it
- red: the turn is finished -- review the result when you get to it

Clicking the dots lists every session with its Ghostty tab name (manual tab
renames included) and how long it has been in its current state. Clicking a
session selects its exact Ghostty tab.

## Requirements

- macOS 13+
- [Claude Code](https://claude.com/claude-code)
- [Ghostty](https://ghostty.org) 1.3+ for tab jumping and tab names
  (the status dots themselves work with any terminal)
- Xcode Command Line Tools (`swiftc`) to build

## Install

The easiest way is to paste this repo URL into Claude Code and say
"do the needful":

```
> install https://github.com/mikromikko/claude-trafficlight and do the needful
```

The traditional way:

```sh
git clone https://github.com/mikromikko/claude-trafficlight.git
cd claude-trafficlight
make install
```

`make install` builds the app, installs it to `~/Applications`, registers a
LaunchAgent so it starts at login, and adds the session-tracking hooks to
`~/.claude/settings.json` (a timestamped backup is created first). Restart
running Claude Code sessions to pick up the hooks; new sessions report
automatically.

On the first tab jump, macOS asks once for Automation permission ("control
Ghostty").

Preview without real sessions: `make demo`, then `make demo-clean`.

## How it works

A small Python hook, registered for six Claude Code lifecycle events, writes
one JSON state file per session to `~/.claude/session-status/`. The menu bar
app (single-file Swift, no dependencies) watches that directory and renders
the dots. Sessions are matched to Ghostty tabs via Ghostty's AppleScript API:
by session topic in the tab title first, then by the launching shell's
working directory. Dead sessions are pruned by checking the recorded pid.

## Uninstall

```sh
make uninstall
```

Removes the app, the LaunchAgent, and the hook entries from
`~/.claude/settings.json`.

## Notes

- The app is ad-hoc codesigned by default, so macOS resets TCC grants on each
  rebuild. For a stable grant, create a self-signed Code Signing certificate
  in Keychain Access and build with `make install SIGN="your cert name"`.
- Tabs are matched heuristically when titles are renamed; when a session
  cannot be identified unambiguously, clicking falls back to activating
  Ghostty instead of guessing.

## License

[MIT](LICENSE)
