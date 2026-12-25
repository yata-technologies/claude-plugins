#!/bin/bash
# tracker-liveness.sh — is the Claude Code process behind a lane still running? (COY-768)
#
# Sourced by the hooks and by worklog-split.sh. Session-id chaining (COY-402)
# may only adopt a lane whose session has ENDED. It used to infer that from the
# mtime of `last-active`, but nothing touches that file during an AI turn, so a
# session a few minutes into a long turn looked exactly like a dead one and its
# time was added to another session's split. No activity signal can fix that: a
# heartbeat on tool calls still goes quiet through one long call or a long
# stretch of thinking. The process either exists or it doesn't, so ask that.
#
# LANE/claude-process holds one line: "<pid> <domain> <start>"
#   pid    — CLAUDE_PID, which Claude Code sets for hook processes.
#   domain — hostname + pid namespace. A pid means nothing on another machine or
#            in another container sharing the checkout; there the answer is
#            `unknown`, not `ended`.
#   start  — process start time, so a recycled pid is not taken for the session.
#
# GNU and BSD userland both: /proc on Linux, `ps -o lstart=` elsewhere.

_tracker_proc_domain() {
  printf '%s/%s' "$(uname -n 2>/dev/null)" "$(readlink /proc/self/ns/pid 2>/dev/null || echo -)"
}

# Prints the start-time identity of <pid>. Returns 1 if there is no such
# process, 2 if this system gives no way to tell.
_tracker_proc_start() {
  local pid="$1" stat fields out
  if [ -r /proc/self/stat ]; then
    stat=$(cat "/proc/$pid/stat" 2>/dev/null) || return 1
    # The command name may hold spaces and parens; fields are fixed after the
    # last ")": [0] is state, [19] is starttime in ticks since boot.
    read -r -a fields <<< "${stat##*) }"
    case "${fields[0]:-}" in Z|X) return 1 ;; esac
    [ -n "${fields[19]:-}" ] || return 2
    printf '%s' "${fields[19]}"
    return 0
  fi
  command -v ps >/dev/null 2>&1 || return 2
  out=$(LC_ALL=C TZ=UTC0 ps -o lstart= -p "$pid" 2>/dev/null | tr -s '[:space:]' '_')
  [ -n "${out//_/}" ] || return 1
  printf '%s' "$out"
}

# tracker_record_process <lane> — note which process owns this lane now. Called
# on SessionStart and on every prompt, since `--resume` moves a lane to a new
# process. With no usable CLAUDE_PID (an older Claude Code) any earlier record is
# removed: it would name a previous process and read as `ended`.
tracker_record_process() {
  local lane="$1" pid="${CLAUDE_PID:-}" start
  case "$pid" in ''|*[!0-9]*) rm -f "$lane/claude-process"; return 0 ;; esac
  if start=$(_tracker_proc_start "$pid"); then
    printf '%s %s %s\n' "$pid" "$(_tracker_proc_domain)" "$start" > "$lane/claude-process"
  else
    rm -f "$lane/claude-process"
  fi
  return 0
}

# tracker_lane_liveness <lane> — prints live | ended | unknown. Only `ended` is
# proof; treat `unknown` as "do not adopt".
tracker_lane_liveness() {
  local pid="" domain="" start="" cur rc=0
  read -r pid domain start 2>/dev/null < "$1/claude-process" || true
  case "$pid" in ''|*[!0-9]*) printf unknown; return 0 ;; esac
  if [ -z "$start" ] || [ "$domain" != "$(_tracker_proc_domain)" ]; then
    printf unknown; return 0
  fi
  cur=$(_tracker_proc_start "$pid") || rc=$?
  case "$rc" in
    0) if [ "$cur" = "$start" ]; then printf live; else printf ended; fi ;;
    1) printf ended ;;
    *) printf unknown ;;
  esac
  return 0
}
