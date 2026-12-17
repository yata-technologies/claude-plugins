#!/bin/bash
# Regression test for COY-650 — kind=ai_autonomous worklogs pass the Tracker
# hooks untouched.
#
# Coyote MCP >= 1.37.0 accepts kind=ai_autonomous on create_worklog: a run with
# no person in the loop, stored all-AI. It REJECTS the call when
# time_human_seconds is non-zero. Before COY-650 the pre-worklog hook injected
# this lane's measured split into every create, so any headless run (`claude
# -p`, cron, launchd) in a Tracker-enabled repo could not record an AI-only
# worklog at all.
#
# Asserts, for kind=ai_autonomous:
#   pre-worklog-hook
#     - injects NO split / start_time / split_source;
#     - stamps agent_session_id (the hook's full session_id) and agent_source
#       (the agent's own, else `unattended`) — COY-672, so the row joins to its
#       Manta session; an agent-supplied id is overwritten;
#     - with no full 36-char session_id, falls back to the 0.15.0 verbatim
#       passthrough (additionalContext only) and says the id was not stamped;
#     - with no tracking window, is NOT denied;
#     - with no session_id, does not exit 2;
#     - does NOT consume the override marker (it belongs to the next human log).
#   post-worklog-hook
#     - writes neither worklog-recorded (Stop-hook wrap-up reminders) nor
#       worklogs-this-session (COY-183 close-out gate);
#     - still records the worklog slug in worklog-slugs-this-session.
# And that kind absent / kind=human keep the old behaviour.
#
# Run: bash coyote-tracker/tests/ai-autonomous-passthrough.test.sh
set -uo pipefail

PLUGIN_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$PLUGIN_ROOT/bin"

pass=0; fail=0
ok()   { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  FAIL %s\n     expected: %s\n     actual:   %s\n' "$1" "$2" "$3"; fail=$((fail+1)); }
is()   { [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
has()  { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "*$2*" "${3:-(empty)}" ;; esac; }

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

# payload <kind|""> <sid|""> — a create_worklog PreToolUse/PostToolUse payload.
payload() {
  jq -cn --arg sid "$2" --arg tool "$BACKEND" --arg kind "$1" '
    {tool_name: $tool,
     tool_input: ({task_slug: "COY-T1", description: "nightly run", activity_id: "act-1",
                   seconds: 60, start_time: "03:00", end_time: "03:01"}
                  + (if $kind != "" then {kind: $kind} else {} end)),
     tool_response: "✅ Worklog recorded: COY-W42 — 1 min on 2026-12-15"}
    + (if $sid != "" then {session_id: $sid} else {} end)'
}

# run_pre <kind> [sid] — sets OUT / RC.
run_pre() {
  payload "$1" "${2-$SID}" \
    | CLAUDE_PROJECT_DIR="$REPO" CLAUDE_PLUGIN_ROOT="$PLUGIN_ROOT" \
        "$BIN/pre-worklog-hook.sh" > "$ROOT/hook.out" 2>/dev/null
  RC=${PIPESTATUS[1]}
  OUT=$(cat "$ROOT/hook.out")
}
run_post() {
  payload "$1" "$SID" \
    | CLAUDE_PROJECT_DIR="$REPO" CLAUDE_PLUGIN_ROOT="$PLUGIN_ROOT" \
        "$BIN/post-worklog-hook.sh" >/dev/null 2>&1
}

field() { printf '%s' "$OUT" | jq -r ".hookSpecificOutput.$1 // \"ABSENT\"" 2>/dev/null; }

# expect_common <label> — what every ai_autonomous outcome shares.
expect_common() {
  local label="$1"
  is  "$label: exits 0" "0" "$RC"
  if ! printf '%s' "$OUT" | jq -e . >/dev/null 2>&1; then
    bad "$label: output is valid JSON" "valid JSON" "${OUT:-(empty)}"; return 1
  fi
  ok  "$label: output is valid JSON"
  has "$label: says the split was skipped, not failed" "split skipped (COY-650), not a failure" "$(field additionalContext)"
  has "$label: names the reason" "kind=ai_autonomous" "$(field additionalContext)"
}

# expect_stamped <label> <agent_source> — COY-672: the session id is stamped,
# and nothing else the agent sent is touched (no split, no start_time).
expect_stamped() {
  local label="$1" src="$2"
  expect_common "$label" || return
  is  "$label: allow (updatedInput needs a decision; nobody to ask)" "allow" "$(field permissionDecision)"
  is  "$label: agent_session_id = the hook's full session_id" "$SID" "$(field updatedInput.agent_session_id)"
  is  "$label: agent_source" "$src" "$(field updatedInput.agent_source)"
  is  "$label: kind kept" "ai_autonomous" "$(field updatedInput.kind)"
  is  "$label: seconds untouched (no split injected)" "60" "$(field updatedInput.seconds)"
  is  "$label: start_time untouched" "03:00" "$(field updatedInput.start_time)"
  is  "$label: end_time untouched" "03:01" "$(field updatedInput.end_time)"
  is  "$label: no time_ai_seconds injected" "ABSENT" "$(field updatedInput.time_ai_seconds)"
  is  "$label: no time_human_seconds injected" "ABSENT" "$(field updatedInput.time_human_seconds)"
  is  "$label: no split_source (server sets autonomous)" "ABSENT" "$(field updatedInput.split_source)"
  has "$label: tells the agent the id was injected" "agent_session_id=$SID" "$(field additionalContext)"
}

# expect_passthrough <label> — the 0.15.0 contract, now only the fallback when
# there is no usable session id: input goes out verbatim, out loud.
expect_passthrough() {
  local label="$1"
  expect_common "$label" || return
  is  "$label: no permissionDecision (normal permission flow)" "ABSENT" "$(field permissionDecision)"
  is  "$label: no updatedInput (input goes out verbatim)" "ABSENT" "$(field updatedInput)"
  has "$label: says the id was NOT stamped" "agent_session_id was NOT stamped" "$(field additionalContext)"
}

echo
echo "COY-650 / COY-672 — pre-worklog-hook: kind=ai_autonomous gets the session id, no split"

setup; seed_lane
run_pre ai_autonomous
expect_stamped "tracked lane" "unattended"
teardown

setup                                   # no lane at all: would be the COY-402 deny
run_pre ai_autonomous
expect_stamped "untracked window" "unattended"
teardown

setup; seed_lane
touch "$LANE/worklog-split-override"
run_pre ai_autonomous
expect_stamped "override marker present" "unattended"
[ -f "$LANE/worklog-split-override" ] \
  && ok  "override marker present: marker NOT consumed (kept for the next human worklog)" \
  || bad "override marker present: marker NOT consumed (kept for the next human worklog)" "marker present" "consumed"
teardown

# The agent's own agent_source is kept; its own agent_session_id is not (it
# cannot know the real one — COY-533).
setup
payload ai_autonomous "$SID" \
  | jq -c '.tool_input += {agent_source: " swf-poc-routine ", agent_session_id: "acf6c337"}' \
  | CLAUDE_PROJECT_DIR="$REPO" CLAUDE_PLUGIN_ROOT="$PLUGIN_ROOT" \
      "$BIN/pre-worklog-hook.sh" > "$ROOT/hook.out" 2>/dev/null
RC=${PIPESTATUS[2]}
OUT=$(cat "$ROOT/hook.out")
expect_stamped "agent passed source + truncated id" "swf-poc-routine"
teardown

echo
echo "COY-672 — no usable session id: verbatim passthrough, out loud"

setup
run_pre ai_autonomous ""                # no session_id: would be exit 2
expect_passthrough "no session_id"
teardown

setup
run_pre ai_autonomous "aaaaaaaa"        # 8-char lane prefix: never sent (COY-533)
expect_passthrough "truncated session_id"
teardown

setup
run_pre ai_autonomous 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"x'
expect_passthrough "session_id with trailing junk"
teardown

echo
echo "COY-650 — other kinds keep the injection"

setup; seed_lane
run_pre ""
is  "kind absent: injected (allow)" "allow" "$(field permissionDecision)"
is  "kind absent: provenance stamped" "coyote-tracker" "$(field updatedInput.agent_source)"
teardown

setup; seed_lane
run_pre human
is  "kind=human: injected (allow)" "allow" "$(field permissionDecision)"
is  "kind=human: kind preserved in updatedInput" "human" "$(field updatedInput.kind)"
teardown

setup
run_pre human
is  "kind=human, untracked window: still denied (COY-402)" "deny" "$(field permissionDecision)"
teardown

echo
echo "COY-650 — post-worklog-hook keeps AI-only worklogs out of the close-out bookkeeping"

setup; seed_lane
run_post ai_autonomous
[ ! -f "$LANE/worklog-recorded" ] \
  && ok  "ai_autonomous: no worklog-recorded (no wrap-up reminders)" \
  || bad "ai_autonomous: no worklog-recorded (no wrap-up reminders)" "absent" "present"
[ ! -s "$LANE/worklogs-this-session" ] \
  && ok  "ai_autonomous: not counted by the COY-183 close-out gate" \
  || bad "ai_autonomous: not counted by the COY-183 close-out gate" "empty" "$(cat "$LANE/worklogs-this-session")"
has "ai_autonomous: slug still recorded locally" "COY-W42" "$(cat "$LANE/worklog-slugs-this-session" 2>/dev/null)"
teardown

setup; seed_lane
run_post ""
[ -f "$LANE/worklog-recorded" ] \
  && ok  "kind absent: worklog-recorded written" \
  || bad "kind absent: worklog-recorded written" "present" "absent"
is  "kind absent: counted by the close-out gate" "COY-T1" "$(cat "$LANE/worklogs-this-session" 2>/dev/null)"
teardown

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
