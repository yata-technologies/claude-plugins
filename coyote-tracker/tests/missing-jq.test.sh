#!/bin/bash
# With jq missing, every hook a person or Claude would notice says so (COY-786).
#
# Every hook parses its input with jq, so a machine without it (WSL, a fresh Mac)
# records nothing. The failure to prevent is silence: pre-worklog-hook.sh read an
# empty tool name, decided the call was not its business, and let a worklog out
# with an invented split.
#
# Run: bash coyote-tracker/tests/missing-jq.test.sh
set -uo pipefail

PLUGIN_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$PLUGIN_ROOT/bin"

pass=0; fail=0
ok()   { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  FAIL %s\n     expected: %s\n     actual:   %s\n' "$1" "$2" "$3"; fail=$((fail+1)); }
is()   { [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
has()  { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "contains: $2" "${3:-(empty)}" ;; esac; }
hasnt(){ case "$3" in *"$2"*) bad "$1" "no: $2" "$3" ;; *) ok "$1" ;; esac; }

# jq is needed to check the JSON; the hooks under test cannot see it.
if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq is required to validate the hook output" >&2
  exit 0
fi

ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
export CLAUDE_CONFIG_DIR="$ROOT/cfg"
REPO="$ROOT/repo"; mkdir -p "$REPO/.claude" "$CLAUDE_CONFIG_DIR"
git -C "$REPO" init -q

# A PATH holding every tool the hooks use except jq. Dropping jq's directory would
# not do: on Linux and on recent macOS it lives in /usr/bin with everything else.
# Wrappers rather than symlinks, because macOS's /usr/bin/git is a shim.
NOJQ="$ROOT/nojq"; mkdir "$NOJQ"
for t in awk basename bash cat comm cut date dirname env find git grep head ls mkdir \
         mktemp mv ps readlink realpath rm sed sort stat tail touch tr uname wc; do
  p=$(command -v "$t") || continue
  printf '#!/bin/bash\nexec %q "$@"\n' "$p" > "$NOJQ/$t"; chmod +x "$NOJQ/$t"
done
is "jq is really hidden" "" "$(env PATH="$NOJQ" /bin/bash -c 'command -v jq')"

SID=aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee
BACKEND=mcp__coyote__coyote_create_worklog

run() {   # run <script> <payload> — sets OUT, RC
  OUT=$(printf '%s' "$2" | PATH="$NOJQ" COYOTE_TRACKER_UNATTENDED=0 \
    CLAUDE_PROJECT_DIR="$REPO" CLAUDE_PLUGIN_ROOT="$PLUGIN_ROOT" "$BIN/$1" 2>/dev/null)
  RC=$?
}

run session-start-hook.sh "{\"session_id\":\"$SID\",\"source\":\"startup\"}"
is    "SessionStart: exits 0"            "0" "$RC"
has   "SessionStart: says NOT ATTACHED"  "NOT ATTACHED" "$OUT"
has   "SessionStart: names jq"           '`jq` is not on PATH' "$OUT"

run user-prompt-hook.sh "{\"session_id\":\"$SID\",\"prompt\":\"hi\"}"
is    "UserPromptSubmit: exits 0"        "0" "$RC"
has   "UserPromptSubmit: names jq"       '`jq` is not installed' "$OUT"

run stop-hook.sh "{\"session_id\":\"$SID\",\"transcript_path\":\"\"}"
is    "Stop: exits 0"                    "0" "$RC"
has   "Stop: names jq"                   '`jq` is not installed' "$OUT"

run statusline.sh "{\"session_id\":\"$SID\",\"cwd\":\"$REPO\"}"
has   "statusline: names jq"             "jq not installed" "$OUT"

for sp in "" " "; do
  run pre-worklog-hook.sh "{\"session_id\":\"$SID\",\"tool_name\":$sp\"$BACKEND\",\"tool_input\":{\"task_slug\":\"COY-T1\",\"seconds\":600}}"
  l="worklog create (separator '$sp')"
  is  "$l: exits 0 — never blocks the worklog" "0" "$RC"
  ctx=$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.additionalContext // ""' 2>/dev/null)
  has "$l: valid JSON saying the split was not injected" "split NOT injected" "$ctx"
  has "$l: names jq"                                     "jq is not installed" "$ctx"
  is  "$l: leaves the permission flow alone" "null" \
      "$(printf '%s' "$OUT" | jq -c '.hookSpecificOutput.permissionDecision' 2>/dev/null)"
done

run pre-worklog-hook.sh "{\"session_id\":\"$SID\",\"tool_name\":\"$BACKEND\",\"tool_input\":{\"kind\":\"ai_autonomous\"}}"
ctx=$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.additionalContext // ""' 2>/dev/null)
has   "ai_autonomous create: names jq"                 "jq is not installed" "$ctx"
hasnt "ai_autonomous create: not called self-reported" "self-reported" "$ctx"

run pre-worklog-hook.sh "{\"tool_name\":\"mcp__coyote__coyote_create_comment\",\"tool_input\":{\"body\":\"\\\"tool_name\\\":\\\"$BACKEND\\\"\"}}"
is    "another tool quoting the worklog tool's name: silent" "" "$OUT"

echo
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
