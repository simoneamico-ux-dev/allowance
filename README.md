<p align="center">
  <img src="docs/icon.png" alt="Allowance icon, two concentric rings" width="128">
</p>

<h3 align="center">Your Claude and Codex allowance, right in the macOS menu bar.<br>Session on top, week below, nothing to maintain.</h3>

<p align="center">
  <img src="docs/menubar.png" alt="Menu bar item with Claude and Codex usage, session on top and week below" width="368">
</p>

## Features

- Live numbers from the tools themselves. `claude -p "/usage"` and `codex app-server` report what the websites show, including usage from other devices and resets granted by the provider. Authentication stays with the installed tools: Allowance never extracts or manages credentials.
- Account aware. Allowance follows the account you get by typing `claude` or `codex` in a new terminal, a configuration moved with `CLAUDE_CONFIG_DIR` or `CODEX_HOME` included. When it moves to another account, the old numbers are dropped as soon as Allowance notices, readings from sessions started before the switch are ignored, and sessions of another configuration never mix in.
- Subscriptions come and go. Sign out and that service leaves the bar as soon as Allowance notices. A lapsed plan leaves when Codex reports no limits twice in a row, or when its windows expire, so a network hiccup is never mistaken for a cancelled plan. It comes back on its own.
- Several Claude Code sessions at once. Each session writes its own snapshot and the most recent observation wins, so an idle session cannot overwrite fresh numbers with old ones.
- Resets on time. When a window resets the percentage drops to zero without waiting for new data.
- Honest when it cannot check. Numbers are checked again when they turn two minutes old, and a minute after a check that fails. Offline, or after a second failed check, numbers over three minutes old give way to a dash instead of passing for current ones. The menu keeps the last values and their age, and Allowance checks again the moment the connection returns.
- A calm cue near the limit. In its last tenth a bar takes the color of its service in the app icon, terracotta for Claude and blue for Codex. The numbers stay black or white.
- Translated into 11 languages. The menu follows the language of your Mac: English, Italian, French, German, Spanish (Spain and Latin America), Brazilian Portuguese, Japanese, Korean, Hindi and Indonesian, the same languages Claude speaks. The limits use Claude's own wording, Quit and Cancel use the macOS one, and any other language falls back to English.
- Near-zero cost. Measured idle on an Apple Silicon MacBook Air: under 0.05 s of CPU per minute and about 20 MB of memory. File changes arrive through FSEvents, live checks run when the numbers turn two minutes old, only while the screen is on, the Mac is in use and the network is there, and the item is redrawn only when a number changes. A full hour of use stays under 1% of one core.
- Your settings stay yours. The Claude Code status line is linked only if none is set, with a minimal edit written only when it changes nothing but its own entry and nobody changed the file meanwhile; a symlinked settings file stays a symlink. Remove it and Allowance will not add it back, and uninstalling cleans every file it touched or none at all.
- A safety net on Claude. `/usage` is a local command; a reply showing it went through the model turns the live check off for a week, while the account is still followed.
- No upkeep by design. No dependencies, every tool call has a deadline, and when a provider changes what it reports Allowance keeps the numbers it has and goes on with the ones that arrive while you use the tools.
- Native to the Mac. VoiceOver reads every percentage and every state, changes come with a dissolve, the item follows light and dark menu bars, and the app is a regular login item you can turn off in System Settings. Universal for Apple Silicon and Intel. Double-click it at any time to see its status; hold Option in the menu to uninstall.

## Install

```
./install.sh
```

Builds `~/Applications/Allowance.app` and opens it. Requires macOS 14, the Xcode command line tools and Claude Code or Codex signed in. A copy built on another Mac is not notarized: the first time, allow it in System Settings > Privacy & Security.

## Development

```
git config core.hooksPath .githooks    # commit message and pre-commit checks
Tests/run.sh                           # logic, status line and translation tests
```

---

<p align="center">MIT License. Not affiliated with Anthropic or OpenAI. The service logos are read from the installed apps at build time.</p>
