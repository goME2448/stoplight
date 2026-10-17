#!/bin/bash
# Claude Code's status line command (wired as statusLine in ~/.claude/settings.json).
# Two jobs, because Claude Code allows one status line and its input is the only place
# it hands out the plan's 5-hour and 7-day usage:
#   1. save that usage block for Stoplight.app (account-wide, so whichever session
#      refreshed last is current for all of them);
#   2. print the line under the prompt: model · effort, folder · branch, context, cost.
root="$HOME/.claude/stoplight"
mkdir -p "$root"
input=$(cat)

tmp="$root/.usage.$$"
# Written then renamed, so the app never reads a half-written file.
if jq -ce '.rate_limits | select(.five_hour or .seven_day)' <<<"$input" > "$tmp" 2>/dev/null; then
  mv "$tmp" "$root/usage.json"
else
  rm -f "$tmp"
fi

IFS=$'\x1f' read -r model effort cwd ctx cost < <(
  jq -r '[(.model.display_name // ""), (.effort.level // ""), (.cwd // .workspace.current_dir // ""),
          (.context_window.used_percentage // ""), (.cost.total_cost_usd // "")]
         | map(tostring) | join("\u001f")' <<<"$input" 2>/dev/null
)

dim=$'\e[2m' reset=$'\e[0m' orange=$'\e[38;5;208m' red=$'\e[31m'
sep="${dim} · ${reset}"
parts=()

head="$model"
[[ -n "$effort" ]] && head+="${sep}${effort}"
[[ -n "$head" ]] && parts+=("$head")

# Folder and branch names reach the terminal raw, so drop every control character:
# the 7-bit ones (ESC) and the 8-bit C1 range, whose U+009B some terminals read as ESC[.
# Decoded strictly first: perl's lax -CS layer passed malformed bytes, and an ESC behind
# a broken lead byte, straight through (invalid bytes become U+FFFD instead).
clean() { perl -MEncode -pe '$_ = encode("UTF-8", decode("UTF-8", $_) =~ s/[\x00-\x1f\x7f-\x9f]//gr)' 2>/dev/null; }

if [[ -n "$cwd" ]]; then
  place="$(basename "$cwd" | clean)"
  # --no-optional-locks: a status refresh must never hold the index lock a commit needs.
  # core.fsmonitor off: a repo's own config could name a program for status to run.
  # Its clean filters still run; that needs a hostile .git/config, and Claude Code's own
  # git status at session start is exposed to it the same way.
  g() { git -C "$cwd" --no-optional-locks -c core.fsmonitor= "$@" 2>/dev/null; }
  if branch=$(g branch --show-current | clean) && [[ -n "$branch" ]]; then
    [[ -n "$(g status --porcelain | head -1)" ]] && branch+="*"
    place+="${sep}${branch}"
  fi
  parts+=("$place")
fi

# Same thresholds as the menu bar: orange from 50%, red from 80%.
if [[ -n "$ctx" ]]; then
  pct=${ctx%.*}
  color=""
  (( pct >= 50 )) && color=$orange
  (( pct >= 80 )) && color=$red
  parts+=("${dim}ctx${reset} ${color}${pct}%${reset}")
fi

# What the session would cost at API prices; the Max plan does not bill it.
[[ -n "$cost" ]] && parts+=("$(printf '$%.2f' "$cost")")

out=""
for p in "${parts[@]}"; do out+="${out:+   }$p"; done
printf '%s' "$out"
exit 0
