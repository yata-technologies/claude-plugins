#!/bin/bash
# Regression test for COY-768 — only a session that has ENDED may be stitched in.
#
# `last-active` does not move during an AI turn, so a session in a long turn used
# to look dead and its time was added to a newly started session's split. These
# cases drive the real hooks with real processes standing in for Claude Code
# (CLAUDE_PID), and never touch the peer's last-active: that is the whole bug.
#
# Run: bash coyote-tracker/tests/chain-liveness.test.sh
# (TRACKER_TEST_PLUGIN_ROOT points it at another plugin tree, to check that the
# suite really fails on a version without the fix.)
set -uo pipefail

PLUGIN_ROOT="${TRACKER_TEST_PLUGIN_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
BIN="$PLUGIN_ROOT/bin"

pass=0; fail=0
ok()   { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  FAIL %s\n     expected: %s\n     actual:   %s\n' "$1" "$2" "$3"; fail=$((fail+1)); }
is()   { [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
has()  { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "contains: $2" "$3" ;; esac; }
file() { [ -e "$1" ] && echo present || echo absent; }
mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq is required for the hook payloads" >&2
  exit 0
fi

SUITE_CFG=$(mktemp -d)
export CLAUDE_CONFIG_DIR="$SUITE_CFG"
export COYOTE_TRACKER_UNATTENDED=0      # the suite itself may run headless
export CLAUDE_CHAIN_MIN_QUIET_S=0       # no need to wait out the quiet floor
export CLAUDE_PLUGIN_ROOT="$PLUGIN_ROOT"

A=aaaaaaaa-1111-4111-8111-111111111111
B=bbbbbbbb-2222-4222-8222-222222222222
C=cccccccc-3333-4333-8333-333333333333
TOOL=mcp__coyote__coyote_create_worklog
PIDS=()

new_proc() { sleep 300 >/dev/null 2>&1 & PROC=$!; PIDS+=("$PROC"); }
end_proc() { kill "$1" 2>/dev/null; wait "$1" 2>/dev/null; }

setup() {
  ROOT=$(mktemp -d); REPO="$ROOT/repo"; S="$REPO/.claude/sessions"
  mkdir -p "$REPO/.claude"
  git -C "$REPO" init -q
  export CLAUDE_PROJECT_DIR="$REPO"
  new_proc; PA=$PROC; new_proc; PB=$PROC
}
teardown() {
  local p
  for p in ${PIDS[@]+"${PIDS[@]}"}; do end_proc "$p"; done
  PIDS=()
  [ -n "${ROOT:-}" ] && rm -rf "$ROOT"
}
trap 'teardown; rm -rf "$SUITE_CFG"' EXIT

# start <sid> <pid> [source]   prompt <sid> <pid>
start()  { printf '{"session_id":"%s","source":"%s"}' "$1" "${3:-startup}" | CLAUDE_PID="$2" "$BIN/session-start-hook.sh" 2>/dev/null; }
prompt() { printf '{"session_id":"%s","prompt":"go"}' "$1" | CLAUDE_PID="$2" "$BIN/user-prompt-hook.sh" >/dev/null 2>&1; }
start_of() { "$BIN/worklog-split.sh" "$1" 2>/dev/null | cut -f7; }
pre()    { printf '{"session_id":"%s","tool_name":"%s","tool_input":{"task_slug":"COY-T1","seconds":1}}' "$1" "$TOOL" | "$BIN/pre-worklog-hook.sh" 2>/dev/null; }
post()   { printf '{"session_id":"%s","tool_name":"%s","tool_input":{"task_slug":"COY-T1"},"tool_response":{"isError":%s,"content":[{"type":"text","text":"created COY-W1"}]}}' "$1" "$TOOL" "${2:-false}" | "$BIN/post-worklog-hook.sh" >/dev/null 2>&1; }
source_of() { printf '%s' "$1" | jq -r '.hookSpecificOutput.updatedInput.split_source // "ABSENT"'; }

# A has worked for 10 minutes and is in an open turn (AI_START, no AI_END).
peer_mid_turn() {
  start "$A" "$PA" >/dev/null; prompt "$A" "$PA"
  A0=$(( $(date +%s) - 600 ))
  printf '%s\n' "$A0" > "$S/$A/timer-start"
  printf 'AI_START %s 00:00:00\n' "$((A0 + 60))" > "$S/$A/turn-log"
}

echo "COY-768 — a live peer in a long turn is never adopted"
setup; peer_mid_turn
out=$(start "$B" "$PB"); prompt "$B" "$PB"; B0=$(cat "$S/$B/timer-start")
is  "it is not nominated" absent "$(file "$S/$B/chain-predecessor")"
case "$out" in
  *continuation*) bad "no continuation is announced" "(none)" "$out" ;;
  *)              ok  "no continuation is announced" ;;
esac
is  "the split covers only this window" "$B0" "$(start_of "$B")"
is  "the worklog is mechanical" mechanical "$(source_of "$(pre "$B")")"
# Even if something nominated it, with last-active unchanged — the 0.17.0 state.
printf '%s %s\n' "$A" "$(mtime "$S/$A/last-active")" > "$S/$B/chain-predecessor"
is  "a nominated live peer is refused at split time" "$B0" "$(start_of "$B")"
is  "the live peer is not marked consumed" absent "$(file "$S/$A/chain-consumed")"
teardown

echo
echo "COY-402 — a session killed mid-turn is still stitched"
setup; peer_mid_turn; end_proc "$PA"
out=$(start "$B" "$PB"); prompt "$B" "$PB"
has "the continuation is announced" "continuation of session aaaaaaaa" "$out"
is  "the split opens at the peer's window" "$A0" "$(start_of "$B")"
is  "a split run does not claim the peer" absent "$(file "$S/$A/chain-consumed")"
out=$(pre "$B")
is  "the worklog is stitched" stitched "$(source_of "$out")"
has "the agent is told a lane was stitched in" "stitched in predecessor lane aaaaaaaa" \
    "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')"
is  "an unfiled worklog does not claim the peer" absent "$(file "$S/$A/chain-consumed")"
post "$B" true
is  "a failed create does not claim the peer" absent "$(file "$S/$A/chain-consumed")"
post "$B"
is  "filing claims the peer for this session" "$B" "$(cat "$S/$A/chain-consumed" 2>/dev/null)"
is  "the claiming session keeps its own stitch" "$A0" "$(start_of "$B")"
# A third session that had nominated the same peer before B filed.
marker=$(cat "$S/$B/chain-predecessor" 2>/dev/null)
end_proc "$PB"; new_proc
start "$C" "$PROC" >/dev/null; prompt "$C" "$PROC"
is  "neither lane is nominated for a third session" absent "$(file "$S/$C/chain-predecessor")"
printf '%s\n' "$marker" > "$S/$C/chain-predecessor"
is  "a third session cannot stitch a claimed lane" "$(cat "$S/$C/timer-start")" "$(start_of "$C")"
teardown

echo
echo "a peer resumed after nomination is dropped"
setup; peer_mid_turn; end_proc "$PA"
start "$B" "$PB" >/dev/null; prompt "$B" "$PB"
new_proc; start "$A" "$PROC" resume >/dev/null
# Match the mtime again, so only the process check can catch it.
printf '%s %s\n' "$A" "$(mtime "$S/$A/last-active")" > "$S/$B/chain-predecessor"
is  "the resumed process counts as live" "$(cat "$S/$B/timer-start")" "$(start_of "$B")"
teardown

echo
echo "undeterminable liveness: nothing adopted, and it is said"
for how in "no record" "another host" "no CLAUDE_PID"; do
  setup; peer_mid_turn
  case "$how" in
    "no record")     rm -f "$S/$A/claude-process" ;;
    "another host")  printf '%s elsewhere/- 1\n' "$PA" > "$S/$A/claude-process" ;;
    "no CLAUDE_PID") start "$A" "" resume >/dev/null ;;
  esac
  end_proc "$PA"
  out=$(start "$B" "$PB"); prompt "$B" "$PB"
  has "$how: the user is to be asked" "cannot be determined" "$out"
  is  "$how: nothing is nominated" absent "$(file "$S/$B/chain-predecessor")"
  teardown
done

echo
echo "a recycled pid is not the same session"
setup; peer_mid_turn
read -r p d _ < "$S/$A/claude-process"
printf '%s %s 1\n' "$p" "$d" > "$S/$A/claude-process"
out=$(start "$B" "$PB")
has "a different start time reads as ended" "continuation of session aaaaaaaa" "$out"
teardown

echo
echo "a peer that already filed its worklog is not stitched"
setup; peer_mid_turn; end_proc "$PA"
printf 'COY-T1\n' > "$S/$A/worklogs-this-session"
start "$B" "$PB" >/dev/null
is  "it is not nominated" absent "$(file "$S/$B/chain-predecessor")"
teardown

echo
echo "chain-liveness: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
