<p align="center">
  <img src="docs/icon.webp" alt="Allowance icon, two concentric rings" width="128">
</p>

<h3 align="center">Your Claude and Codex allowance, right in the macOS menu bar.<br>Session on top, week below, nothing to maintain.</h3>

<p align="center">
  <img src="docs/menubar.webp" alt="Menu bar item with Claude and Codex usage, session on top and week below" width="368"><br><br>
  <a href="https://github.com/simoneamico-ux-dev/allowance/releases/latest/download/Allowance.dmg"><strong>Download</strong></a>
</p>

## Features

- Live numbers from the tools themselves. `claude -p "/usage"` and `codex app-server` report what the websites show, including usage from other devices and resets granted by the provider. Authentication stays with the installed tools: Allowance never extracts or manages credentials.
- Account aware. Allowance follows the account you get by typing `claude` or `codex` in a new terminal, a configuration moved with `CLAUDE_CONFIG_DIR` or `CODEX_HOME` included. When it moves to another account, the old numbers are dropped as soon as Allowance notices, readings from sessions started before the switch are ignored, even after the clock is corrected, and sessions of another configuration never mix in.
- Subscriptions come and go. Sign out and that service leaves the bar as soon as Allowance notices. A lapsed plan leaves when Codex reports no limits twice in a row, or when its windows expire, so a network hiccup is never mistaken for a cancelled plan. It comes back on its own.
- Several Claude Code sessions at once. Each session saves its own snapshot, dated by its last real reply, an error from the API excluded: Claude Code also touches transcripts nobody is using, so an idle session never passes old numbers for fresh ones. Unchanged numbers are saved again once a reply comes 15 seconds after the saved one. The newest usable observation wins for each window, and the older of the windows still running gives the numbers their age. When the live check and the latest status line reading tell the same usage one point apart in the same window, the higher number stays, so the bar never flickers between the two. Allowance ignores observations more than five minutes ahead of the clock.
- Resets on time. When a window resets the percentage drops to zero without waiting for new data; when every window has reset, the service leaves the bar until new numbers arrive.
- Honest when it cannot check. Once numbers are over three minutes old, a missing connection or a failed check turns them into dashes. If the first check failed while the numbers were still fresh, they stay until a second failure and the same age threshold. Dashes stay until a newer reading arrives, even after the connection returns or Allowance restarts. The menu keeps the last values and their age.
- A calm cue near the limit. In its last tenth a bar takes the color of its service in the app icon, terracotta for Claude and blue for Codex. The numbers stay black or white.
- Translated into 11 languages. The menu follows the language of your Mac: English, Italian, French, German, Spanish (Spain and Latin America), Brazilian Portuguese, Japanese, Korean, Hindi and Indonesian, the same languages Claude speaks. The limits use Claude's own wording, Quit and Cancel use the macOS one, and any other language falls back to English.
- Near-zero cost. Measured idle on an Apple Silicon MacBook Air, Allowance used under 0.05 s of CPU per minute and about 20 MB of memory. File changes arrive through FSEvents, and the bar redraws when its appearance changes. A full hour of use stays under 1% of one core.
- Automatic checks run while the screen is on, the Mac is in use and the network is available. Allowance checks within half a minute of the numbers turning two minutes old. After a first failure it retries exactly a minute after the answer, then returns to two-minute intervals. Fresh files postpone checks for up to ten minutes so account changes still come through. Reconnecting prompts a check. Opening the menu requests numbers over 15 seconds old at most once per service every 15 seconds.
- Your settings stay yours. The Claude Code status line is linked only if none is set, with a minimal edit written only when it changes nothing but its own entry and nobody changed the file meanwhile; a symlinked settings file stays a symlink. Remove it and Allowance will not add it back. Uninstalling cleans every file it touched; if a step fails it puts back what it had already changed, except a file someone else changed in the meantime, which it leaves alone.
- A safety net on Claude. A reply showing that the local `/usage` command went through the model suspends live requests for a week. Allowance still follows the account and reads snapshots, but nothing can confirm Claude's numbers meanwhile, so they turn to dashes at three minutes, as when offline.
- No upkeep by design. No dependencies, every tool call has a deadline, and when a provider changes what it reports Allowance keeps the numbers it has and goes on with the ones that arrive while you use the tools.
- Updates itself, quietly. Copies downloaded from GitHub check once a day whether a newer version exists. These are the only requests Allowance makes on its own, and they carry nothing about you or your usage. A new version is installed only after macOS confirms it is signed and notarized by the same developer, while the menu is closed and the Mac is idle, and if it does not start the previous version is put back; when an update cannot happen on its own, a row in the menu leads to the download page. To turn this off, open the menu with Option held and uncheck Automatic Updates. Copies built from source never check.
- Native to the Mac. VoiceOver reads every percentage and every state, changes come with a dissolve, the item follows light and dark menu bars, and the app is a regular login item you can turn off in System Settings. Universal for Apple Silicon and Intel. Double-click it at any time to see its status; hold Option in the menu to uninstall.

## Install

Open the downloaded image and drag Allowance to Applications. Requires macOS 14 and Claude Code or Codex signed in. Without `jq` the app still checks live limits, but the status line skips snapshots.

To build it from source instead:

```
./install.sh
```

Builds `~/Applications/Allowance.app` and opens it, with the Xcode command line tools. A copy built on another Mac is not notarized. On first launch, allow it in System Settings > Privacy & Security.

## Development

```
git config core.hooksPath .githooks    # commit message and pre-commit checks
Tests/run.sh                           # logic, status line and translation tests (needs jq, in /usr/bin since macOS 15)
```

---

<p align="center">MIT License. Not affiliated with Anthropic or OpenAI. The service logos are read from the installed apps at launch.</p>
