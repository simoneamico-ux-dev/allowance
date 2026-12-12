<p align="center">
  <img src="docs/icon.png" alt="Allowance icon, two concentric rings" width="128">
</p>

<h3 align="center">Your Claude and Codex allowance, right in the macOS menu bar.<br>Session on top, week below, nothing to maintain.</h3>

<p align="center">
  <img src="docs/menubar.png" alt="Menu bar item with Claude and Codex usage, session on top and week below" width="372">
</p>

## Features

- Live numbers from the tools themselves. `claude -p "/usage"` and `codex app-server` report what the websites show, including usage from other devices and resets granted by the provider. No token is ever read.
- Account aware. Switch Claude or Codex to another account and the old numbers are dropped right away.
- Subscriptions come and go. Sign out and that service leaves the bar at once; let a plan lapse and it leaves after a second confirmation, so a network hiccup is never mistaken for a cancelled plan. It comes back on its own.
- Several Claude Code sessions at once. The most recent observation wins, so an idle session cannot overwrite fresh numbers with old ones.
- Resets on time. When a window resets the percentage drops to zero without waiting for new data.
- Translated into 11 languages. The menu follows the language of your Mac: English, Italian, French, German, Spanish (Spain and Latin America), Brazilian Portuguese, Japanese, Korean, Hindi and Indonesian, the same languages Claude speaks. The limits use Claude's own wording, Quit and Cancel use the macOS one, and any other language falls back to English.
- Near-zero cost. Measured idle: under 0.05 s of CPU per minute and about 20 MB of memory. File changes arrive through FSEvents, live checks run every two minutes only while the screen is on and the Mac is in use, and the item is redrawn only when a number changes. A full hour of use stays under 1% of one core.
- Your settings stay yours. The Claude Code status line is linked only if none is set, with a minimal edit that keeps the file's formatting and is written only if the result is still valid JSON.
- A safety net on Claude. `/usage` is a local command; if it ever started going through the model, the app would notice from the first reply and stop asking.
- No maintenance by design. No dependencies, under 800 lines of Swift. If a provider changes what it reports, the app keeps going with the numbers that arrive while you use the tools.
- One self-installing app. Universal for Apple Silicon and Intel, it starts at login from its first launch. Hold Option in the menu to uninstall.

## Install

```
./install.sh
```

Builds `~/Applications/Allowance.app` and opens it. To use it on another Mac, copy the app: it needs no developer tools. Requires macOS 14 and Claude Code or Codex signed in.

## Development

```
Tests/run.sh    # 42 tests plus translation checks: parsers, account switching, settings edits, stale sessions
```

---

<p align="center">Not affiliated with Anthropic or OpenAI. The service logos are read from the installed apps at build time.</p>
