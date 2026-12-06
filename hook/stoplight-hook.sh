#!/bin/bash
# Claude Code runs this on session lifecycle events (wired in ~/.claude/settings.json).
# It records each session's state as one small JSON file that Stoplight.app reads.
# It must never disturb a session: stdout from some events is injected into
# Claude's context, so nothing is ever printed, and every path exits 0.
exec >/dev/null 2>&1

root="$HOME/.claude/stoplight"
dir="$root/sessions"
skip="$root/skip"
mkdir -p "$dir" "$skip"

# Unit separator, not tab: read collapses runs of whitespace delimiters, so an
# empty field between tabs would shift every field after it.
IFS=$'\x1f' read -r event sid cwd transcript ntype tool source prompt < <(
  jq -r '[.hook_event_name, .session_id, .cwd, .transcript_path, (.notification_type // ""),
          (.tool_name // ""), (.source // ""),
          ((.prompt // "") | gsub("[\\s\u001f]+"; " ") | .[0:200])]
         | map(. // "" | tostring) | join("\u001f")'
)
[[ -n "$sid" ]] || exit 0
file="$dir/$sid.json"

if [[ "$event" == "SessionEnd" ]]; then
  rm -f "$file" "$skip/$sid"
  exit 0
fi
[[ -e "$skip/$sid" ]] && exit 0

# Every tool call fires PostToolUse; when the light is already gray, skip the
# rewrite so the hook costs one jq call on the hot path.
if [[ "$event" == "PostToolUse" || "$event" == "PostToolUseFailure" ]] && [[ -e "$file" ]] &&
   [[ "$(jq -r .state "$file")" == "working" ]]; then
  exit 0
fi

case "$event" in
  SessionStart)
    # compact fires mid-turn when the context fills; it must not reset the light.
    [[ "$source" == "compact" && -e "$file" ]] && exit 0
    state=ready detail="" ;;
  UserPromptSubmit) state=working detail="" ;;
  PostToolUse|PostToolUseFailure) state=working detail="" ;;
  PermissionRequest) state=needs detail="needs approval" ;;
  PreToolUse)
    case "$tool" in
      AskUserQuestion) state=needs detail="has a question" ;;
      ExitPlanMode) state=needs detail="plan ready for review" ;;
      *) exit 0 ;;
    esac ;;
  Notification)
    case "$ntype" in
      permission_prompt) state=needs detail="needs approval" ;;
      elicitation_dialog|elicitation_url_dialog|agent_needs_input) state=needs detail="needs input" ;;
      *) exit 0 ;;
    esac ;;
  Stop) state=done detail="" ;;
  *) exit 0 ;;
esac

if [[ ! -e "$file" ]]; then
  # First sighting: find the claude process this hook belongs to (the hook may sit
  # under a shell or two), learn its tab, and decide whether anyone is watching.
  pid=$PPID claude=""
  for _ in 1 2 3 4 5; do
    [[ "$(ps -o comm= -p "$pid" | sed 's#.*/##')" == "claude" ]] && { claude=$pid; break; }
    pid=$(ps -o ppid= -p "$pid" | tr -d ' ')
    [[ -z "$pid" || "$pid" == 1 ]] && break
  done
  [[ -n "$claude" ]] || exit 0
  tty=$(ps -o tty= -p "$claude" | tr -d ' ')
  args=" $(ps -o args= -p "$claude") "
  # Unattended runs (claude -p from a script or a schedule) use print mode with no terminal:
  # mark them once so later events exit on the first test above.
  if [[ "$tty" == "??" || -z "$tty" || "$args" == *" -p "* || "$args" == *" --print "* ]]; then
    touch "$skip/$sid"
    exit 0
  fi
  started=$(date +%s)
  stored_prompt=""
else
  claude=$(jq -r .pid "$file")
  tty=$(jq -r .tty "$file")
  started=$(jq -r .started "$file")
  stored_prompt=$(jq -r '.prompt // ""' "$file")
fi

[[ -n "$prompt" ]] || prompt="$stored_prompt"

tmp="$file.$$"
jq -n --arg sid "$sid" --arg state "$state" --arg detail "$detail" --arg cwd "$cwd" \
      --arg tty "$tty" --argjson pid "$claude" --argjson started "$started" \
      --argjson updated "$(date +%s)" --arg prompt "$prompt" --arg transcript "$transcript" \
  '{session_id: $sid, state: $state, detail: (if $detail == "" then null else $detail end),
    cwd: $cwd, tty: $tty, pid: $pid, started: $started, updated: $updated,
    prompt: $prompt, transcript: $transcript}' > "$tmp" && mv -f "$tmp" "$file"
exit 0
