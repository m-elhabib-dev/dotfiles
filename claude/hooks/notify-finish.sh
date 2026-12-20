#!/usr/bin/env bash
# Desktop notifications for Claude Code; clicking one jumps to that Claude's window and tmux pane.
#   notify-finish.sh start    UserPromptSubmit: remember when the task started, close the old alert
#   notify-finish.sh finish   Stop: "finished" with project, workspace, task name and duration
#   notify-finish.sh input    Claude is waiting for an answer or a permission
# Nothing is shown while you are already looking at that Claude.
set -u
mode=${1:-finish}
input=$(cat)
IFS=$'\t' read -r id transcript cwd < <(jq -r '[.session_id // "unknown", .transcript_path // "-", .cwd // "-"] | @tsv' <<<"$input")
id=${id//[^A-Za-z0-9-]/}
state=${XDG_RUNTIME_DIR:-/tmp}/claude-notify
mkdir -p "$state"
f=$state/$id

# stop waiting for a click on this session's previous notification
drop_waiter() {
    local old
    old=$(cat "$f.waiter" 2>/dev/null) || return 0
    rm -f "$f.waiter"
    grep -qsz 'Claude Code' "/proc/$old/cmdline" && kill "$old" 2>/dev/null
}

if [ "$mode" = start ]; then
    date +%s >"$f.start"
    drop_waiter
    if [ -s "$f.id" ]; then
        gdbus call --session -d org.freedesktop.Notifications -o /org/freedesktop/Notifications \
            -m org.freedesktop.Notifications.CloseNotification "$(cat "$f.id")" >/dev/null
        rm -f "$f.id"
    fi
    exit 0
fi

dir=${CLAUDE_PROJECT_DIR:-$cwd}
if [ "$dir" = "$HOME" ]; then project="~ (home)"; else project=$(basename "$dir"); fi

# Task name: the /rename title, else the automatic session title, else the last prompt
task=
if [ -r "$transcript" ]; then
    task=$(grep -E '"type":"(custom-title|ai-title|last-prompt)"' "$transcript" | jq -rRs '
        [split("\n")[] | fromjson?] |
        ((map(select(.type == "custom-title").customTitle) | last)
         // (map(select(.type == "ai-title").aiTitle) | last)
         // (map(select(.type == "last-prompt").lastPrompt) | last)
         // "") | gsub("\\s+"; " ") | if length > 90 then .[:89] + "…" else . end')
fi

# Window: climb from this process (or the tmux client showing this pane) to a sway window
pane=${TMUX_PANE:-}
pid=$$
if [ -n "$pane" ]; then
    session=$(tmux display-message -p -t "$pane" '#{session_id}')
    pid=$(tmux list-clients -t "$session" -F '#{client_activity} #{client_pid}' | sort -rn | awk 'NR == 1 {print $2}')
fi
# lines: pid con_id focused workspace
windows=$(swaymsg -t get_tree | jq -r '.. | objects | select(.type? == "workspace") | .name as $w
    | .. | objects | select(.pid?) | "\(.pid) \(.id) \(.focused) \($w)"')
con= focused= ws=
while [ "${pid:-0}" -gt 1 ]; do
    read -r _ con focused ws < <(awk -v p="$pid" '$1 == p {print; exit}' <<<"$windows")
    [ -n "$con" ] && break
    pid=$(ps -o ppid= -p "$pid" | tr -d ' ')
done

# already looking at it: focused window, and the visible pane when in tmux
if [ "$focused" = true ]; then
    [ -z "$pane" ] && exit 0
    [ "$(tmux display-message -p -t "$pane" '#{window_active}#{pane_active}')" = 11 ] && exit 0
fi

esc() { local s=${1//&/\&amp;}; s=${s//</\&lt;}; printf '%s' "${s//>/\&gt;}"; }
raw_task=${task:-Untitled task}
task=$(esc "$raw_task")
project=$(esc "$project")

if [ "$mode" = input ]; then
    icon=claude-input sound=message-new-instant expire=20000
    title="Claude needs you"
    body="$task"$'\n'"$project | workspace ${ws:-?}"
else
    icon=claude-done sound=complete expire=8000
    title=$raw_task
    body="$project | workspace ${ws:-?}"
    if start=$(cat "$f.start" 2>/dev/null); then
        s=$(( $(date +%s) - start ))
        if [ $s -ge 3600 ]; then took="$((s / 3600))h $((s % 3600 / 60))m"
        elif [ $s -ge 60 ]; then took="$((s / 60))m $((s % 60))s"
        else took="${s}s"; fi
        body+=" | $took"
    fi
fi

# quiet sound, unless Do Not Disturb or a recording/game is holding popups back
if [ "$(swaync-client -sw -D)" != true ] && [ "$(swaync-client -sw -I)" != true ]; then
    setsid -f pw-play --volume 0.35 "/usr/share/sounds/freedesktop/stereo/$sound.oga" >/dev/null 2>&1
fi

drop_waiter
replace=()
[ -s "$f.id" ] && replace=(-r "$(cat "$f.id")")
export f con pane
# shellcheck disable=SC2016
setsid -f bash -c '
    while read -r line; do
        case $line in
            default|jump)
                [ -n "$con" ] && swaymsg "[con_id=$con] focus" >/dev/null
                [ -n "$pane" ] && tmux select-window -t "$pane" \; select-pane -t "$pane" ;;
            *[!0-9]*|"") ;;
            *) echo "$line" >"$f.id" ;;
        esac
    done < <(echo $BASHPID >"$f.waiter"; exec notify-send -p "$@")
' claude-code -a "Claude Code" -i "$HOME/.config/swaync/icons/$icon.svg" -t "$expire" "${replace[@]}" \
    -A default=Open -A jump="Jump to workspace ${ws:-?}" "$title" "$body" >/dev/null 2>&1
