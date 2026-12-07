# Stoplight

A macOS menu bar app with one light for every Claude Code session running in Terminal. Work in another window and see at a glance which session wants you back.

<img src="docs/menubar.png" width="220" alt="Stoplight in light and dark menu bars: four session lights with plan usage beside them, and a second row with no sessions and usage in orange and red">

## The lights

- **Green**: your turn. The session finished, just opened, or you pressed Esc.
- **Yellow**: stuck on you mid-run: a question, a plan to review, a permission prompt.
- **Gray**: working. Leave it alone.

A session given a color with `/color` shows that color instead of green.

Beside the lights sit the plan's usage limits, `5h 19%   7d 7%`, orange from 50% and red from 80%. The menu lists when each one resets.

Click the lights for the list of sessions, each under its Claude Code name (or its `/rename` name), and click one to jump to its Terminal tab. Unattended `claude -p` runs, from a script or a schedule, never show up.

## Arranging Terminal windows

The same menu tiles the Terminal windows on the current Space into **Columns**, **Rows**, a **Grid**, or **Main + Stack** (the frontmost window takes the left half). Each screen's windows tile on their own screen, and minimized windows and other Spaces are left alone.

- **Keep Arranged** (on by default) refits the remaining windows to the chosen pattern whenever a Terminal window is minimized, restored, closed or opened. Switching Spaces never tiles the windows found there, and windows dragged by hand stay put until the next such change.
- **Control-Option-arrow** swaps the frontmost Terminal window with its neighbor in that direction. The two trade frames, so the pattern holds. The shortcut exists only while Terminal is in front; every other app keeps the chord.

## How it works

```mermaid
flowchart LR
  subgraph T ["Terminal.app"]
    CC["Claude Code<br/>one session per tab"]
  end
  HOOK["stoplight-hook.sh<br/>runs on 9 hook events"]
  SL["stoplight-statusline.sh<br/>the status line command"]
  subgraph F ["~/.claude/stoplight/"]
    S["sessions/*.json<br/>state, tty, pid"]
    U["usage.json<br/>5-hour and 7-day limits"]
  end
  TR["session transcripts"]
  APP["Stoplight.app<br/>menu bar"]

  CC -->|"hook event"| HOOK --> S
  CC -->|"status line input"| SL --> U
  CC -->|"writes"| TR
  S -->|"polled every second"| APP
  U --> APP
  TR -.->|"Esc, title, /color"| APP
  APP -->|"AppleScript: jump to a tab, tile windows"| T
```

**Session state comes from Claude Code hooks.** `hook/stoplight-hook.sh` runs on nine session events (start, prompt, tool use, permission requests, questions, notifications, stop, end) and writes one small JSON file per session to `~/.claude/stoplight/sessions/`. Some hook output is fed back into Claude's context, so the hook never prints anything and always exits 0: it can't disturb a session even when it fails. It finds the session's Terminal tab through the process's tty, and it skips print-mode runs, which have no terminal.

**The app polls that folder once a second.** It drops sessions whose process has died. Pressing Esc fires no hook, so for busy sessions it also reads the end of the transcript to catch the interrupt.

**Usage comes from the status line.** The 5-hour and 7-day limits reach only one place: the input Claude Code hands to its `statusLine` command. `hook/stoplight-statusline.sh` saves that block for the app, then prints the terminal's status line:

```
Opus 5.5 · high   myproject · main*   ctx 9%   $0.65
```

That's the model and effort, the folder and branch (`*` means uncommitted changes), context used, and the session's cost at API prices. Folder and branch names are stripped of control characters before printing, so a crafted name can't slip terminal escape codes into the status line. The numbers refresh only while some session is open.

## Install

Needs macOS 14 or later, the Swift 6 toolchain (Xcode 16 or its Command Line Tools), `jq`, and Terminal.app. The tab jump and window arranging use Terminal's AppleScript, so other terminals aren't supported.

1. Build and install:

   ```
   scripts/build.sh
   ```

   This installs `~/Applications/Stoplight.app` and copies both scripts to `~/.claude/stoplight/`. It signs with your Apple Development identity when you have one, so macOS remembers the "control Terminal" permission across rebuilds. Set `STOPLIGHT_SIGN_IDENTITY` to choose one. Without one it signs ad hoc, and macOS asks again after each rebuild.

2. Wire the hooks and status line into `~/.claude/settings.json`, merging with any hooks you already have:

   ```json
   {
     "hooks": {
       "SessionStart": [{ "hooks": [{ "type": "command", "command": "$HOME/.claude/stoplight/stoplight-hook.sh" }] }],
       "UserPromptSubmit": [{ "hooks": [{ "type": "command", "command": "$HOME/.claude/stoplight/stoplight-hook.sh" }] }],
       "PreToolUse": [{ "matcher": "AskUserQuestion|ExitPlanMode", "hooks": [{ "type": "command", "command": "$HOME/.claude/stoplight/stoplight-hook.sh" }] }],
       "PermissionRequest": [{ "hooks": [{ "type": "command", "command": "$HOME/.claude/stoplight/stoplight-hook.sh" }] }],
       "PostToolUse": [{ "hooks": [{ "type": "command", "command": "$HOME/.claude/stoplight/stoplight-hook.sh" }] }],
       "PostToolUseFailure": [{ "hooks": [{ "type": "command", "command": "$HOME/.claude/stoplight/stoplight-hook.sh" }] }],
       "Notification": [{ "matcher": "permission_prompt|elicitation_dialog|elicitation_url_dialog|agent_needs_input", "hooks": [{ "type": "command", "command": "$HOME/.claude/stoplight/stoplight-hook.sh" }] }],
       "Stop": [{ "hooks": [{ "type": "command", "command": "$HOME/.claude/stoplight/stoplight-hook.sh" }] }],
       "SessionEnd": [{ "hooks": [{ "type": "command", "command": "$HOME/.claude/stoplight/stoplight-hook.sh" }] }]
     },
     "statusLine": { "type": "command", "command": "~/.claude/stoplight/stoplight-statusline.sh" }
   }
   ```

   This replaces any status line you already have. To keep your own, have it also write the `rate_limits` block of its input to `~/.claude/stoplight/usage.json`; otherwise the usage numbers freeze.

3. `open ~/Applications/Stoplight.app` and allow it to control Terminal when macOS asks. **Open at Login** is in its menu.

## Development

- `Stoplight --snapshot out.png` draws the lights on light and dark menu bars (the image above) and prints the live menu rows, so changes can be checked without screen-recording permission.
- `Stoplight --arrange grid` and `Stoplight --swap right` print the AppleScript a pattern or swap would run, without running it.

## Uninstall

Remove the Stoplight entries from `hooks` and `statusLine` in `~/.claude/settings.json`, quit the app, then delete `~/Applications/Stoplight.app` and `~/.claude/stoplight/`.

## License

MIT. See [LICENSE](LICENSE).
