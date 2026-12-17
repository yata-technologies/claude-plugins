#!/bin/bash
# Regression test for COY-634 — the Tracker stays out of unattended runs.
#
# A run with no person in the loop (`claude -p`, cron / launchd, a scheduled
# routine) used to get a timer window like any session: SessionStart minted
# timer-start, the split counted its turns as a human's, the turn-ts prepend told
# it to stop and ask a user to /clear, and a worklog without kind=ai_autonomous
# went in with a measured-looking human share.
#
# Claude Code reports a headless session itself: CLAUDE_CODE_SESSION_ATTENDED=0
# and CLAUDE_CODE_ENTRYPOINT=sdk-cli for `claude -p` (interactive: 1 / cli),
# measured on 2.1.347 from inside a SessionStart hook. COYOTE_TRACKER_UNATTENDED
# overrides both ways.
#
# Asserts:
#   tracker_unattended_reason — the signal matrix, including the override and
#     that other sdk-* entrypoints are NOT treated as unattended.
#   session-start-hook — unattended: no timer-start on startup / clear / resume
#     (an existing human window is left as is), a notice naming the signal.
#     Attended: timer minted as before.
#   user-prompt-hook — unattended: turn-ts says "unattended run", never TIMER
#     MISSING; no turn-log, no healed timer.
#   stop-hook — unattended: silent, no AI_END, no healed timer.
#   pre-worklog-hook — unattended: kind absent / human is denied with the
#     ai_autonomous remedy; kind=ai_autonomous still passes (COY-650); the
#     override marker still works. Attended: the COY-402 deny is unchanged.
#
# Every hook runs with the attended/entrypoint variables set explicitly, so the
# result does not depend on the shell the suite is launched from.
#
# Run: bash coyote-tracker/tests/unattended-run.test.sh
set -uo pipefail

PLUGIN_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$PLUGIN_ROOT/bin"

pass=0; fail=0
ok()   { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  FAIL %s\n     expected: %s\n     actual:   %s\n' "$1" "$2" "$3"; fail=$((fail+1)); }
is()   { [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
has()  { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "*$2*" "${3:-(empty)}" ;; esac; }
hasnt(){ case "$3" in *"$2"*) bad "$1" "no *$2*" "$3" ;; *) ok "$1" ;; esac; }
present() { [ -e "$2" ] && ok "$1" || bad "$1" "present: $2" "absent"; }
absent()  { [ -e "$2" ] && bad "$1" "absent: $2" "present" || ok "$1"; }

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq is required for the hook payloads" >&2
  exit 0
fi

SUITE_CFG=$(mktemp -d)
export CLAUDE_CONFIG_DIR="$SUITE_CFG"

SID=aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee
START=1700000000
BACKEND=mcp__coyote__coyote_create_worklog

setup() {
  ROOT=$(mktemp -d)
  REPO="$ROOT/repo"
  mkdir -p "$REPO/.claude"
  git -C "$REPO" init -q -b main 2>/dev/null || { mkdir -p "$REPO"; git -C "$REPO" init -q; }
  git -C "$REPO" config user.email t@example.com
  git -C "$REPO" config user.name test
  printf 'sessions/\n' > "$REPO/.claude/.gitignore"
  git -C "$REPO" add -A
  git -C "$REPO" commit -qm init
  LANE="$REPO/.claude/sessions/$SID"
}
teardown() { [ -n "${ROOT:-}" ] && rm -rf "$ROOT"; ROOT=; }
trap 'teardown; rm -rf "$SUITE_CFG"' EXIT

seed_lane() {
  mkdir -p "$LANE"
  printf '%s\n' "$START" > "$LANE/timer-start"
  printf 'AI_START %s 00:00:00\n' "$START" > "$LANE/turn-log"
}

# MODE selects the environment every hook below runs under:
#   attended   — interactive Claude Code (SESSION_ATTENDED=1, ENTRYPOINT=cli)
#   headless   — `claude -p` (SESSION_ATTENDED=0, ENTRYPOINT=sdk-cli)
#   forced-on  — interactive, but the launcher says COYOTE_TRACKER_UNATTENDED=1
#   forced-off — headless, but COYOTE_TRACKER_UNATTENDED=0
hook() {
  local script="$1"; shift
  local att ep ovr=""
  case "$MODE" in
    attended)   att=1; ep=cli ;;
    headless)   att=0; ep=sdk-cli ;;
    forced-on)  att=1; ep=cli; ovr=1 ;;
    forced-off) att=0; ep=sdk-cli; ovr=0 ;;
  esac
  env -u COYOTE_TRACKER_UNATTENDED \
    CLAUDE_CODE_SESSION_ATTENDED="$att" CLAUDE_CODE_ENTRYPOINT="$ep" \
    ${ovr:+COYOTE_TRACKER_UNATTENDED="$ovr"} \
    CLAUDE_PROJECT_DIR="$REPO" CLAUDE_PLUGIN_ROOT="$PLUGIN_ROOT" \
    "$BIN/$script" "$@"
}

# run_start <source> — sets OUT.
run_start() {
  OUT=$(jq -cn --arg sid "$SID" --arg src "$1" '{session_id: $sid, source: $src}' \
    | hook session-start-hook.sh 2>/dev/null)
}
run_prompt() {
  OUT=$(jq -cn --arg sid "$SID" '{session_id: $sid, prompt: "triage the nightly queue"}' \
    | hook user-prompt-hook.sh 2>/dev/null)
}
run_stop() {
  OUT=$(jq -cn --arg sid "$SID" '{session_id: $sid, transcript_path: ""}' \
    | hook stop-hook.sh 2>/dev/null)
}
# run_pre <kind|""> — sets OUT.
run_pre() {
  OUT=$(jq -cn --arg sid "$SID" --arg tool "$BACKEND" --arg kind "$1" '
    {session_id: $sid, tool_name: $tool,
     tool_input: ({task_slug: "COY-T1", description: "nightly run", activity_id: "act-1",
                   seconds: 60, start_time: "03:00", end_time: "03:01"}
                  + (if $kind != "" then {kind: $kind} else {} end))}' \
    | hook pre-worklog-hook.sh 2>/dev/null)
}
field() { printf '%s' "$OUT" | jq -r ".hookSpecificOutput.$1 // \"ABSENT\"" 2>/dev/null; }

# --- detector ----------------------------------------------------------------
echo
echo "COY-634 — tracker_unattended_reason"

# reason <ATTENDED> <ENTRYPOINT> <OVERRIDE> — "" means unset. Prints the reason
# or ATTENDED.
reason() {
  env -u CLAUDE_CODE_SESSION_ATTENDED -u CLAUDE_CODE_ENTRYPOINT -u COYOTE_TRACKER_UNATTENDED \
    ${1:+CLAUDE_CODE_SESSION_ATTENDED="$1"} ${2:+CLAUDE_CODE_ENTRYPOINT="$2"} \
    ${3:+COYOTE_TRACKER_UNATTENDED="$3"} \
    bash -c '. "$1"; tracker_unattended_reason || printf ATTENDED' _ "$BIN/tracker-unattended.sh"
}
is "interactive (1 / cli)"                         "ATTENDED"                        "$(reason 1 cli '')"
is "claude -p (0 / sdk-cli)"                       "CLAUDE_CODE_SESSION_ATTENDED=0"  "$(reason 0 sdk-cli '')"
is "old Claude Code, -p (unset / sdk-cli)"         "CLAUDE_CODE_ENTRYPOINT=sdk-cli"  "$(reason '' sdk-cli '')"
is "ATTENDED=1 wins over sdk-cli"                  "ATTENDED"                        "$(reason 1 sdk-cli '')"
is "other SDK host (unset / sdk-ts) is attended"   "ATTENDED"                        "$(reason '' sdk-ts '')"
is "nothing set (old CLI, CI shell) is attended"   "ATTENDED"                        "$(reason '' '' '')"
is "override 1 on an interactive session"          "COYOTE_TRACKER_UNATTENDED=1"     "$(reason 1 cli 1)"
is "override 0 on a headless session"              "ATTENDED"                        "$(reason 0 sdk-cli 0)"
is "override true"                                 "COYOTE_TRACKER_UNATTENDED=true"  "$(reason '' '' true)"
is "unknown override value falls through"          "CLAUDE_CODE_SESSION_ATTENDED=0"  "$(reason 0 sdk-cli maybe)"

# --- SessionStart --------------------------------------------------------------
echo
echo "COY-634 — session-start-hook"

for src in startup clear resume; do
  setup; MODE=headless
  run_start "$src"
  absent  "headless $src: no timer-start"                "$LANE/timer-start"
  absent  "headless $src: no turn-log"                   "$LANE/turn-log"
  has     "headless $src: says the timer was not started" "timer NOT started" "$OUT"
  has     "headless $src: names the signal"               "CLAUDE_CODE_SESSION_ATTENDED=0" "$OUT"
  has     "headless $src: names the remedy"               'kind: \"ai_autonomous\"' "$(printf '%s' "$OUT" | jq -Rs .)"
  hasnt   "headless $src: no auto-start banner"           "timer auto-started" "$OUT"
  teardown
done

setup; MODE=headless; seed_lane
run_start resume
is      "headless resume of a human lane: its window is left as is" "$START" "$(cat "$LANE/timer-start")"
teardown

setup; MODE=attended
run_start startup
present "attended startup: timer-start minted"          "$LANE/timer-start"
has     "attended startup: auto-start banner"           "timer auto-started" "$OUT"
teardown

setup; MODE=forced-on
run_start startup
absent  "COYOTE_TRACKER_UNATTENDED=1: no timer-start"   "$LANE/timer-start"
teardown

setup; MODE=forced-off
run_start startup
present "COYOTE_TRACKER_UNATTENDED=0 on -p: timer-start minted" "$LANE/timer-start"
teardown

# --- UserPromptSubmit ----------------------------------------------------------
echo
echo "COY-634 — user-prompt-hook"

setup; MODE=headless
run_prompt
has     "headless: turn-ts says unattended"             "unattended run (CLAUDE_CODE_SESSION_ATTENDED=0)" "$OUT"
has     "headless: still carries the clock"             "[turn-ts " "$OUT"
hasnt   "headless: never TIMER MISSING"                 "TIMER MISSING" "$OUT"
hasnt   "headless: never asks for /clear"               "/clear" "$OUT"
absent  "headless: no turn-log written"                 "$LANE/turn-log"
absent  "headless: no timer healed into existence"      "$LANE/timer-start"
teardown

setup; MODE=attended
run_prompt
has     "attended, no window: TIMER MISSING unchanged"  "TIMER MISSING" "$OUT"
teardown

# --- Stop ----------------------------------------------------------------------
echo
echo "COY-634 — stop-hook"

setup; MODE=headless
mkdir -p "$LANE"
run_stop
is      "headless: silent"                              "" "$OUT"
absent  "headless: no AI_END appended"                  "$LANE/turn-log"
absent  "headless: no timer healed into existence"      "$LANE/timer-start"
teardown

setup; MODE=attended; seed_lane
run_stop
has     "attended: AI_END appended as before"           "AI_END" "$(cat "$LANE/turn-log")"
teardown

# --- PreToolUse ----------------------------------------------------------------
echo
echo "COY-634 — pre-worklog-hook"

for k in "" human; do
  label="headless, kind=${k:-absent}"
  setup; MODE=headless
  run_pre "$k"
  is      "$label: denied"                             "deny" "$(field permissionDecision)"
  has     "$label: says unattended"                    "unattended run (CLAUDE_CODE_SESSION_ATTENDED=0)" "$(field permissionDecisionReason)"
  has     "$label: gives the ai_autonomous remedy"     'kind: "ai_autonomous"' "$(field permissionDecisionReason)"
  hasnt   "$label: not the ask-the-user COY-402 text"  "Tell the user" "$(field permissionDecisionReason)"
  teardown
done

setup; MODE=headless
run_pre ai_autonomous
# Not denied: allowed with the session id stamped (COY-672), no split.
is      "headless, kind=ai_autonomous: not denied"      "allow" "$(field permissionDecision)"
has     "headless, kind=ai_autonomous: COY-650 pass"    "split skipped (COY-650)" "$(field additionalContext)"
is      "headless, kind=ai_autonomous: no split injected" "ABSENT" "$(field updatedInput.time_human_seconds)"
has     "headless, kind=ai_autonomous: session id stamped (COY-672)" "agent_session_id=" "$(field additionalContext)"
teardown

setup; MODE=headless; mkdir -p "$LANE"
touch "$LANE/worklog-split-override"
run_pre ""
is      "headless + override marker: override path (ask)" "ask" "$(field permissionDecision)"
absent  "headless + override marker: marker consumed"   "$LANE/worklog-split-override"
teardown

setup; MODE=attended
run_pre ""
is      "attended, no window: COY-402 deny unchanged"   "deny" "$(field permissionDecision)"
has     "attended, no window: COY-402 text"             "no tracking window" "$(field permissionDecisionReason)"
teardown

setup; MODE=attended; seed_lane
run_pre ""
hasnt   "attended, tracked lane: not denied"            "deny" "$(field permissionDecision)"
teardown

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
