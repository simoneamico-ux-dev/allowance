<p align="center">
  <img src="docs/icon.webp" alt="Allowance icon, two concentric rings" width="128">
</p>

<h3 align="center">Your Claude and Codex allowance, in the macOS menu bar.<br>Session on top, week below, nothing to maintain.</h3>

<p align="center">
  <img src="docs/bar.webp" alt="Menu bar item with Claude and Codex usage, session on top and week below" width="368"><br><br>
  <a href="https://github.com/simoneamico-ux-dev/allowance/releases/latest/download/Allowance.dmg"><strong>Download</strong></a><br>
  <sub>For macOS 15 or later</sub>
</p>

## At a glance

- **The same numbers as the website.** Allowance asks Claude Code and Codex directly, so it also counts your usage from your other devices.
- **When it can't check, it tells you.** Without a connection, numbers that grow old turn into dashes instead of passing for current ones.
- **Your data stays on your Mac.** Allowance shares nothing it reads with anyone and never uses, copies or sends your credentials. The only requests it makes on its own go to GitHub, to check for a new version, once a day, and to download it.
- **A quiet cue near the limit.** In the last tenth of a limit, its bar takes the color of the service.
- **Almost no weight.** At most about 16 minutes of battery over 8 hours of use, and about 20 MB of memory.¹
- **It speaks your language.** It follows the language of your Mac, in 11 languages, with the words you already know from Claude and macOS.
- **It updates itself quietly.** New versions install while you're not using your Mac, and if one doesn't start, the previous one comes back.

## How it works

### Where the numbers come from

Each limit applies to a window of time, five hours or one week, and resets when the window ends. About once a minute, while you use your Mac, Allowance asks Claude Code (`claude -p "/usage"`) and Codex (`codex app-server`) for the limits, and they answer with the same values as the websites, including usage from other devices and resets granted by the provider. Signing in stays with these tools, so Allowance never extracts or uses credentials. Of Claude Code's files it reads the settings, where it adds its status line, and the configuration, where it looks only at the account in use, while its status line searches each conversation only for the time of the last reply. Nothing else in these files is kept or changed, and nothing Allowance reads ever leaves your Mac. To work, Allowance keeps in `~/.cache/allowance` only how much of your limits you've used and when, your account IDs and where your conversations are kept, never credentials or their content, and to avoid the macOS default that would let anyone using your Mac with another user account read that folder, Allowance makes it accessible only to yours.

While you work in Claude Code, its status line also saves a snapshot of the limits with every reply, so Allowance gets fresh numbers without making any extra request. Each open session saves its own, dated by its last real reply and not by the moment it's written, because Claude Code also runs the status line in sessions nobody is using, and it's exactly this date that stops a session idle for hours from passing old numbers off as new. The status line looks for that reply in at most the last megabyte of the conversation file. Besides the limits and that date, the snapshot records only where the conversation is kept, when it started and the configuration in use, to tell the sessions apart. A reply with an API error doesn't count, and when the numbers don't change, the snapshot is written again at most every 15 seconds. If your PATH led to a folder of your project, as some setups do, a program there with the name of one of the status line's commands would run in its place, on its own after every reply and with your permissions, even if you never ran anything from the project yourself. So the status line ignores your PATH and takes its commands only from `/usr/bin` and `/bin`, folders that macOS protects from any change, even by an administrator.

Between the live check and the snapshots, the most recent reading wins for each limit. Codex also records the limits in its session logs while you work, and Allowance looks only for the limits and their time, in at most the last megabyte of each log. A log that lacks a window leaves the one already known in place. When the session and the week come from different readings, the menu shows the age of the older one, so no number looks more recent than it is, while a window that has already reset doesn't count, because its zero needs no confirmation. If the live check and a snapshot differ by just one point in the same window, the difference comes from rounding and the higher number stays, because within a window usage can only grow. Readings dated more than five minutes ahead of the Mac's clock are ignored: they can only come from a clock that was running fast and was then corrected and, if they counted, they would stay the most recent until that time, hiding every real reading.

### Account and plan

Allowance follows the account you would get by typing `claude` or `codex` in a new terminal, even when the configuration has been moved with `CLAUDE_CONFIG_DIR` or `CODEX_HOME`, as long as you set the variable with `export` in your shell profile, such as `~/.zshrc`. A change to the variable takes effect within six hours, when Allowance looks for the tools again. If you set it only in an alias, Allowance hides that service rather than show another account's numbers, and if you set it only in a shell function, Allowance can't see it and shows the account of the default configuration. It reads the account at every check, so it notices a switch or a sign-out as soon as you open the menu and, otherwise, within two minutes while you use your Mac, or within ten if you're working with that tool in the meantime. When you switch accounts, the old account's numbers disappear and sessions started before the switch are no longer read, not even if the Mac's clock is later moved back and those sessions look newer than the switch, while sessions that use another configuration always stay separate. If the disk is full or the cache can't be written, the switch still holds until Allowance quits, and after a restart the first check notices it again.

If you sign out, that service leaves the bar at the next check. A later Claude Code might keep the account where Allowance doesn't look, and you would seem signed out while you're still signed in. So when the account disappears while its numbers remain, Allowance asks Claude Code for fresh ones before hiding Claude. If they arrive, Claude stays as the same account, though a switch then goes unnoticed until the account can be read again, and if they don't, Claude leaves within two checks, without ever pausing live requests. An account written in a form Allowance doesn't recognize still counts as signed in, so Claude Code is asked as usual and, without numbers, Claude only gets dashes. With an expired plan, instead, Codex answers that the account has neither the 5-hour limit nor the weekly one, for example on the free plan, whose only limit lasts 30 days, and Allowance waits for the second answer in a row, because a single one could be a mistake on the provider's side; Claude Code, on the other hand, doesn't report it, so the service leaves the bar when its windows end and no new ones arrive. An answer that never arrives, for example without a connection, is never mistaken for a cancelled subscription and only produces dashes. In both cases the service comes back on its own.

Some plans have only the weekly limit, and with them the bar shows just the week, centered beside the symbol, while the menu has no row for the 5-hour limit. Allowance learns this from Claude Code and Codex themselves and never from snapshots or logs, which can miss a limit on any plan, and if you change plan, the 5-hour limit comes back with the first numbers that include it. So that a future update of Claude Code or Codex doesn't make the 5-hour limit disappear by mistake, it goes away only when their answer leaves no doubt, never while the name of a limit, even a new one, still mentions the session or five hours.

### When it checks

Allowance checks only when the screen is on, the Mac is in use and the network is available:

- within 20 seconds of the numbers turning a minute old;
- after an error, a minute after the answer, so an outage never adds requests;
- right away when the connection comes back;
- when you open the menu (for numbers older than 15 seconds), at most once every 15 seconds per service.

If Claude Code or Codex has just saved fresh numbers for all the limits of your plan, Allowance waits up to ten minutes before asking it again.

When a window resets, its percentage drops to zero right away, without waiting for new data. When all the windows of a service have reset, the service leaves the bar until the next check: with an active plan it comes back at zero within two minutes while you use your Mac, with an expired plan no more numbers arrive and it doesn't come back.

### When it can't check

Allowance prefers a dash to a number it can't confirm:

- once the numbers are more than two minutes old, a missing connection or a failed check turns them into dashes, and a check is marked as failed when it misses one of the numbers or when Claude Code says it couldn't refresh them;
- if only the first check fails while the numbers are still recent, the numbers stay until the second error and the same two minutes;
- the dashes stay until newer numbers replace the old ones, even if the connection comes back or Allowance restarts.

On a menu bar of any color the dashes stay visible, because they take the weight macOS gives secondary text, and they grow stronger with Increase contrast.

Meanwhile the menu keeps the last values and shows their age next to the name of the service. While the menu is open, its numbers, ages and countdowns update in place, and a service that leaves the bar shows Not Available with dashes instead of its old numbers. A service that appears in the meantime, the first numbers included, joins the menu the next time you open it, and an item with nothing left to show takes the app icon in place of its old numbers and hides once the menu closes.

Claude has one more safeguard. `/usage` is a command that Claude Code handles by itself, without going through the model; if a reply shows that it reached the model, which would use up your limits, Allowance pauses live requests for a week. A reply cut off at the time limit, or one that doesn't show whether the model was involved, can't rule that out either, so after two such replies in a row live requests pause for an hour, and each further one doubles the pause, up to a week. A reply that shows the command stayed local starts the count again, as Allowance does every time it starts. In both cases it keeps following the account and reading the snapshots, but since nothing can confirm Claude's numbers in the meantime, after two minutes they turn into dashes, as when offline.

### Near the limit

In the last tenth of a limit, its bar takes the color the service has in the app icon, terracotta for Claude and blue for Codex. The numbers stay white or black, to keep them as readable as possible.

### Claude Code settings

Allowance adds its own status line only if you don't already have one. The change is minimal and is written only if it changes nothing but its own entry and nobody has edited the file in the meantime. A settings file kept as a symbolic link stays one, and if you remove the line, Allowance doesn't add it back.

Uninstalling cleans up every file Allowance has touched. If a step fails, Allowance puts back what it had already changed, except a file someone else edited in the meantime, which it leaves as it is.

### Updates

Once a day Allowance checks whether a newer version exists, and when a check or a download doesn't succeed it tries again an hour later. With the download of a new version, these are the only requests it makes on its own, to GitHub, and they carry nothing about you or your usage. A new version is installed only after macOS has confirmed that it's signed and notarized by the same developer, with the menu closed and the Mac idle, and if it doesn't start, the previous version comes back. A new version that needs a newer macOS than the Mac has waits, with no row in the menu, until macOS is updated. When an update can't install itself, a row appears in the menu that leads to the download page, where you install it the same way as the first time. This happens when the app belongs to another user of the Mac, sits in a folder you can't write to or no longer matches its own signature, when the new version fails verification or doesn't download after three attempts, and when a new version didn't start and the previous one came back. It also happens when the app sits on a disk that ignores ownership, as most external disks do by default, because there macOS would ask for an administrator's password to open the new version's disk image. Finally, the row also appears after 14 days on which Allowance couldn't confirm it's up to date, whatever kept its checks or installations from succeeding. Only days on which Allowance gets to check can count, so days with the Mac off or offline never do, and days asleep only if a check runs during one of the brief wakes macOS makes in the background. Checks go on in the meantime, so the row goes away by itself as soon as one confirms that Allowance is up to date or the new version installs, while clicking it starts the 14-day count over. To turn updates off, open the menu while holding Option, the key that shows hidden menu items in macOS, and uncheck Automatic Updates. Copies built from source, instead, never look for updates and are updated with `git pull` followed by `./install.sh`.

### Built to last

Allowance has no dependencies, and every call to Claude Code or Codex has a time limit, so a stuck tool doesn't get Allowance stuck too. When that time runs out, Allowance stops waiting but closes the tool only 25 seconds later, because it may be renewing your sign-in, and closing it halfway through could sign you out. The numbers arrive by two independent routes, the live check and what the tools write while you use them. If an update to Claude Code or Codex changes the format of one of them, Allowance doesn't mistake what it doesn't recognize for real numbers and carries on with the other, showing dashes only when neither can confirm them. This way it stays useful even before an updated version of Allowance comes out.

macOS tells Allowance when the tools write a file, and when a file appears in the folders where they get installed (FSEvents), so it doesn't have to check all the time. The same goes for drawing the bar: Claude Code's status line rewrites its snapshot often, but if the numbers stay the same the bar isn't redrawn, and instead of updating at fixed intervals Allowance wakes up only at the exact moment something has to change, such as a window resetting at the expected time or numbers that, without confirmation, turn into dashes when the two minutes run out.

The symbols in the bar, an asterisk for Claude and a prompt for Codex, are drawn by Allowance itself and look the same on every Mac, whether the apps of the two services are installed or not. They don't depend on files of other apps, which could change with any of their updates, and they don't use the logos of Anthropic and OpenAI, which belong to them.

### On the Mac

VoiceOver reads every percentage and every state, changes arrive with a dissolve, and the item follows light and dark menu bars. Allowance is a regular login item, which you can turn off in System Settings, and it runs natively on Apple silicon and Intel. When no service has numbers to show it takes no space in the bar, and if you open it again with a double-click from the Applications folder or from Spotlight, it appears for a minute and opens its menu, so you can see its status at any time. If you install Claude Code or Codex after Allowance, the new tool appears in the bar on its own as soon as it has numbers to show. Allowance looks for the tools the way a new terminal would find them, when it starts and then every six hours while you use your Mac. A tool the terminal doesn't find is looked for in the folders where these tools get installed (`~/.claude/local`, `~/.local/bin`, `~/.npm-global/bin`, `/opt/homebrew/bin` and `/usr/local/bin`), but only in those that exist and that nobody but you, macOS or an administrator can change, so another account on the same Mac can't put a program there for Allowance to run. Between searches, it notices a new one in two ways: when its program appears in a folder of the PATH it found or in one of those folders, or when the tool, at its first start, creates its configuration folder (`~/.claude` or `~/.codex`, or the one set with `CLAUDE_CONFIG_DIR` or `CODEX_HOME`). It misses both when the program ends up in a folder added to the PATH in the meantime, such as that of a Node version installed later, and the configuration folder doesn't appear where Allowance expects it. That happens when the folder already existed at the last search, because the tool had already been used on your Mac through an app or an editor extension that includes it, or when you moved it in the meantime with one of those two variables. Allowance then doesn't ask the tool for its limits until the next search, or until you open Allowance again, so its numbers can arrive only from what it writes while you use it.

The menu follows the language of your Mac: English, Italian, French, German, Spanish (Spain and Latin America), Brazilian Portuguese, Japanese, Korean, Hindi and Indonesian. The names of the limits are the ones Claude uses, for both services, while Quit and Cancel are the macOS ones, and any other language falls back to English.

## Install

It installs the way you're used to on macOS, by opening the downloaded DMG and dragging Allowance down onto the Applications folder, where the arrow points. The DMG and the app are signed with a Developer ID, which identifies who publishes them and lets macOS notice any later change. They're also notarized, which means Apple scanned them for malicious software before they were published, and they could be revoked if a problem came up later. On first launch macOS checks the signature and the notarization and only asks for the confirmation it asks for every app downloaded from the Internet. Allowance supports macOS 15 or later and needs Claude Code, Codex or both, with an account signed in. To save the status line snapshots it uses `jq`, included in macOS.

To uninstall it, open the menu while holding Option and choose Uninstall Allowance. This removes the login item, the status line and the cached data, then the app moves to the Trash on its own.

To build it from source instead, you need the Xcode command line tools:

```
./install.sh
```

The command creates `~/Applications/Allowance.app` and opens it. First it closes the copies already open, since the new one would hand over to them, and if one doesn't quit it stops without changing anything. A copy built on another Mac isn't notarized, so on first launch you would have to allow it in System Settings > Privacy & Security.

## Development

```
git config core.hooksPath .githooks    # commit message checks and checks before every commit
Tests/run.sh                           # logic, status line and translation tests (needs jq, included in macOS)
Tests/run.sh view snapshots            # only the groups of logic tests named, for a quick check while working on them
Tools/icon.sh                          # the app icon, compiled again after a change to Tools/appicon.swift (needs Xcode)
```

Before every commit that changes more than Markdown files, such as this README, the hook runs the tests, which cover the logic, the status line and the translations: every language must translate the same sentences as English, with the same placeholders. The tests run in a temporary folder and never touch the real files. The logic tests come in groups, and each group runs in a process of its own, with a new home and a clean environment, so no group depends on what another left behind and the shell settings of whoever runs them can't change the result. Each group's name appears next to its results. The same tests also run on GitHub, on Apple silicon and Intel, with every macOS version in the [test workflow](.github/workflows/tests.yml), and a release is signed only from a commit that passed them all there.

---

<p align="center"><sub>¹ Measured on a MacBook Air with M1 in the most demanding case, with Claude Code and Codex not in use, so Allowance asks them for the numbers every minute. While you use them, the numbers arrive from their files and most checks are skipped.</sub></p>

<p align="center"><sub>MIT License. Allowance is an independent app, not affiliated with or endorsed by Anthropic or OpenAI. Claude and Codex are trademarks of their respective owners.</sub></p>
