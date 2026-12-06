# Stoplight

A menu bar light for every Claude Code session running in Terminal, so you can work
in another window and see at a glance which session wants you back.

- **Green**: your turn (finished, just opened, or you pressed Esc)
- **Yellow**: stuck on you mid-run (a question, a plan to review, a permission prompt)
- **Dim gray**: working, leave it alone

A session given a color with `/color` shows that color instead of green.

Beside the lights sit the plan's usage limits, `5h 19%   7d 7%`: orange from 50%,
red from 80%. The menu lists when each one resets.

Click the lights for the list (each session by its Claude Code name, or a `/rename` name if you gave it one); click a session to jump to its Terminal tab.
Unattended `claude -p` runs (from a script or a schedule) never show up.

**Arrange Terminal Windows** in the menu tiles every Terminal window showing on the
current Space (minimized ones and other Spaces are left alone) into Columns, Rows, a
Grid, or Main + Stack (the frontmost window takes the left half). Each screen's windows
tile on their own screen. `Stoplight --arrange grid` prints the script without running it.

The pattern you pick is remembered (checked in the menu), and with **Keep Arranged** on
(the default) the remaining windows refit to it whenever a Terminal window is minimized,
restored, closed or opened. Switching Spaces never tiles the windows found there. A
refit of Main + Stack keeps the main window where it is. Windows you drag by hand stay
put until the next such change.

With a Terminal window in front, **Control-Option-arrow** swaps it with the window next
to it in that direction, so you choose which window sits in which spot. The two trade
frames, so the pattern stays intact and the next Arrange keeps the order. The shortcut
exists only while Terminal is frontmost; every other app keeps the chord. From the main
cell of Main + Stack, up and down reach the top and bottom of the stack. `Stoplight
--swap right` prints the script without running it.

## How it works

`hook/stoplight-hook.sh` is wired into `~/.claude/settings.json` as a hook on
SessionStart, UserPromptSubmit, PreToolUse (AskUserQuestion, ExitPlanMode),
PermissionRequest, PostToolUse(Failure), Notification, Stop and SessionEnd. It writes
one JSON file per session to `~/.claude/stoplight/sessions/`. The app polls that
folder once a second, drops sessions whose process has died, and reads the end of
each busy session's transcript to catch Esc, which fires no hook.

`hook/stoplight-statusline.sh` is Claude Code's `statusLine` command. Its input is the
only place Claude Code hands out the 5-hour and 7-day usage, so it saves that block to
`~/.claude/stoplight/usage.json`, then prints the terminal's status line:
`Opus 5.5 · high   thornlabs · main*   ctx 9%   $0.65` (`*` = uncommitted changes, ctx
orange from 50% and red from 80%, cost at API prices, which the Max plan does not bill).
Any other status line would have to keep writing usage.json, or the menu bar numbers
freeze. They refresh only while some session is open; a window whose reset time has
passed reads 0%.

## Build

    scripts/build.sh

Builds, signs with your Apple Development identity (so the "control Terminal"
permission survives rebuilds; set `STOPLIGHT_SIGN_IDENTITY` to choose one, and with
none it signs ad hoc), installs `~/Applications/Stoplight.app` and copies the
hook to `~/.claude/stoplight/`. Then `open ~/Applications/Stoplight.app`.

`Stoplight --snapshot out.png` renders the lights on light and dark menu bars and prints the live menu rows.

## Uninstall

Delete the `hooks` and `statusLine` blocks from `~/.claude/settings.json` (the pre-install copy is
`~/.claude/settings.json.pre-stoplight`), quit the app, then remove
`~/Applications/Stoplight.app` and `~/.claude/stoplight/`.
