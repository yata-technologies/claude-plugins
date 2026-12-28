#!/bin/bash
# The scripts that open, pause, repair and close a lane's window (COY-786).
#
# worklog-split.sh is well tested on hand-written turn-logs. This suite covers what
# WRITES those logs and what deletes them: the SessionStart / UserPromptSubmit / Stop
# hooks, away.sh, heal-timer.sh, timer-stop.sh, carry-over-ack.sh, the sweep. A
# mistake in any of them changes recorded time and still looks like a clean split.
#
# The clock is a `date` shim driven by a file, so hours replay in milliseconds.
# `head` rejects negative counts as BSD head does: that is how away.sh was broken on
# macOS without any Linux test noticing.
#
# Run: bash coyote-tracker/tests/lane-lifecycle.test.sh
set -uo pipefail

PLUGIN_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$PLUGIN_ROOT/bin"

pass=0; fail=0
ok()   { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  FAIL %s\n     expected: %s\n     actual:   %s\n' "$1" "$2" "$3"; fail=$((fail+1)); }
is()   { [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }
has()  { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "contains: $2" "${3:-(empty)}" ;; esac; }
# refuses <label> <script> [args] — the script must exit non-zero.
refuses() { local l="$1"; shift; if run "$@" >/dev/null 2>&1; then bad "$l" "non-zero exit" "0"; else ok "$l"; fi; }

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq is required for the hook payloads" >&2
  exit 0
fi

SUITE=$(mktemp -d)
trap 'rm -rf "$SUITE"' EXIT
CLOCK="$SUITE/clock"

SHIMS="$SUITE/shims"; mkdir "$SHIMS"
cat > "$SHIMS/date" <<SHIM
#!/bin/bash
[ "\$*" = "+%s" ] && exec cat "$CLOCK"
exec "$(command -v date)" "\$@"
SHIM
cat > "$SHIMS/head" <<SHIM
#!/bin/bash
prev=
for a in "\$@"; do
  case "\$prev\$a" in -n-[0-9]*|-c-[0-9]*) echo "head: illegal line count -- \$a" >&2; exit 1 ;; esac
  prev="\$a"
done
exec "$(command -v head)" "\$@"
SHIM
chmod +x "$SHIMS/date" "$SHIMS/head"
if PATH="$SHIMS:$PATH" head -n -1 /dev/null >/dev/null 2>&1; then
  bad "the head shim rejects -n -1" "non-zero exit" "0"
else
  ok "the head shim rejects -n -1"
fi

SID=aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee
SID2=aaaaaaaa-ffff-4ccc-8ddd-eeeeeeeeeeee   # same first 8 characters
SID3=bbbbbbbb-bbbb-4ccc-8ddd-eeeeeeeeeeee
T0=1700000000
VERSION=$(jq -r .version "$PLUGIN_ROOT/.claude-plugin/plugin.json")

n=0
setup() {
  n=$((n+1)); REPO="$SUITE/repo$n"; mkdir -p "$REPO/.claude"
  # The lane-root index lives here, keyed by session id: shared between cases, it
  # would send this case's hooks to the previous case's repo.
  export CLAUDE_CONFIG_DIR="$SUITE/cfg$n"; mkdir "$CLAUDE_CONFIG_DIR"
  git -C "$REPO" init -q
  printf '%s\n' "$VERSION" > "$REPO/.claude/.coyote-tracker-initialized"   # skip scaffolding
  SESS="$REPO/.claude/sessions"; LANE="$SESS/$SID"; LOG="$LANE/turn-log"
  at 0
}
at()   { printf '%s\n' "$((T0 + $1))" > "$CLOCK"; }
run()  {
  local s="$1"; shift
  PATH="$SHIMS:$PATH" COYOTE_TRACKER_UNATTENDED=0 \
    CLAUDE_PROJECT_DIR="$REPO" CLAUDE_PLUGIN_ROOT="$PLUGIN_ROOT" "$BIN/$s" "$@"
}
seed()   { mkdir -p "$SESS/$1"; echo "$T0" > "$SESS/$1/timer-start"; : > "$SESS/$1/turn-log"; }
start()  { OUT=$(jq -cn --arg s "$SID" --arg src "$1" '{session_id:$s,source:$src}' | run session-start-hook.sh 2>/dev/null); }
prompt() { OUT=$(jq -cn --arg s "$SID" --arg p "$1" '{session_id:$s,prompt:$p}' | run user-prompt-hook.sh 2>/dev/null); }
stop()   {   # stop [last assistant text]
  jq -cn --arg t "${1:-done}" '{type:"assistant",message:{content:[{type:"text",text:$t}]}}' > "$SUITE/transcript"
  OUT=$(jq -cn --arg s "$SID" --arg t "$SUITE/transcript" '{session_id:$s,transcript_path:$t}' | run stop-hook.sh 2>/dev/null)
}
split()   { run worklog-split.sh "$SID" 2>"$SUITE/err" | cut -f1-3 | tr '\t' ' '; }
markers() { awk '{printf "%s%s", (NR>1?" ":""), $1}' "$LOG"; }
timer()   { cat "$LANE/timer-start" 2>/dev/null || echo absent; }
lanes()   { ls "$SESS" | tr '\n' ' ' | sed 's/ $//'; }

echo "/:aw and /:bk — a session with an hour's lunch"
setup
start startup
at 60;   prompt "do the thing"
at 360;  stop
at 420;  prompt "/coyote-tracker:aw"
at 425;  OUT=$(run away.sh start "${SID:0:8}")
has "away start is acknowledged" "Away noted" "$OUT"
at 430;  stop
is "/aw drops its own AI_START and its AI_END" "AI_START AI_END AWAY_START" "$(markers)"
at 4030; prompt "/coyote-tracker:bk"
at 4035; OUT=$(run away.sh end "${SID:0:8}")
has "away end reports the interval" "Away this interval: 1h 0m 10s" "$OUT"
at 4040; stop
at 4100; prompt "carry on"
at 4200; stop
is "the log brackets the break" \
   "AI_START AI_END AWAY_START AWAY_END AI_START AI_END" "$(markers)"
at 4260
# 4260 elapsed - 3610 away = 650; AI is 300 + 100; the rest is Human.
is "the split excludes the break (total ai human)" "650 400 250" "$(split)"
is "and warns about nothing" "" "$(cat "$SUITE/err")"

echo "Bare aw / bk typed as a prompt give the same split"
setup
start startup
at 60;   prompt "do the thing"
at 360;  stop
at 425;  prompt "aw"
at 430;  stop
at 4035; prompt " bk "
at 4040; stop
at 4100; prompt "carry on"
at 4200; stop
at 4260
is "total ai human" "650 400 250" "$(split)"

echo "away.sh edges"
setup; seed "$SID"
echo "AWAY_START $T0 00:00:00" > "$LOG"
run away.sh start "$SID" >/dev/null
is "a marker already written is not doubled" "AWAY_START" "$(markers)"
refuses "an unknown session is an error" away.sh start 99999999
seed "$SID2"
refuses "an ambiguous prefix is an error" away.sh start "${SID:0:8}"
is "and neither lane is touched" "AWAY_START/0" "$(markers)/$(wc -c < "$SESS/$SID2/turn-log" | tr -d ' ')"

echo "SessionStart keeps or resets the window"
setup
start startup
is "startup opens a window"      "$T0" "$(timer)"
at 60; prompt "x"; at 90; stop
at 7200; start startup
is "a re-fired startup keeps it" "$T0" "$(timer)"
is "and keeps the turn-log" "AI_START AI_END" "$(markers)"
start resume
is "resume keeps it"             "$T0" "$(timer)"
start clear
is "clear starts a new one"      "$((T0+7200))" "$(timer)"
is "and empties the turn-log"    "" "$(markers)"
rm -rf "$LANE"; at 9000; start resume
is "resuming a swept lane opens a new window" "$((T0+9000))" "$(timer)"

echo "heal-timer.sh — a lost timer-start is rebuilt"
setup; seed "$SID"; rm "$LANE/timer-start"
printf 'AI_END %s x\nAI_START %s x\nAI_START %s x\n' "$((T0+5))" "$((T0+10))" "$((T0+50))" > "$LOG"
at 100; prompt "next"
is "from the earliest start marker" "$((T0+10))" "$(timer)"
has "and the turn says so" "healed from turn-log" "$OUT"
rm "$LANE/timer-start"; : > "$LOG"
run heal-timer.sh "$SID" >/dev/null
is "an empty log heals nothing (a closed session stays closed)" "absent" "$(timer)"

echo "timer-stop.sh removes only the lane it was given"
setup; seed "$SID"; seed "$SID2"; seed "$SID3"
refuses "an ambiguous prefix is an error" timer-stop.sh "${SID:0:8}"
refuses "an unknown session is an error"  timer-stop.sh 99999999
refuses "no argument is an error"         timer-stop.sh
is "none of those removed a lane" "$SID $SID2 $SID3" "$(lanes)"
run timer-stop.sh "${SID3:0:8}" >/dev/null
is "a prefix removes its lane and no other" "$SID $SID2" "$(lanes)"
run timer-stop.sh --all >/dev/null
is "--all removes the rest" "" "$(lanes)"

echo "The close marker, the close-out gate and carry-over-ack.sh"
CLOSE=$'All done.\n🛑 Session closed.'
setup; seed "$SID"; seed "$SID3"
at 10; stop 'I will emit 🛑 Session closed. later'
is "a marker quoted mid-line does not close" "$SID $SID3" "$(lanes)"
stop "$CLOSE"
is "the marker on its own line removes this lane only" "$SID3" "$(lanes)"

setup; seed "$SID"
echo COY-T1 > "$LANE/worklogs-this-session"
at 10; stop "$CLOSE"
has "an open worklogged task blocks the close" "GATE BLOCKED" "$OUT"
is  "and the timer keeps running" "$T0" "$(timer)"
refuses "an ack needs a reason" carry-over-ack.sh "${SID:0:8}"
run carry-over-ack.sh "${SID:0:8}" "continues tomorrow" >/dev/null
at 20; stop "$CLOSE"
is  "an ack lets it close" "" "$(lanes)"
has "and its reason is reported" "continues tomorrow" "$OUT"

setup; seed "$SID"
echo COY-T1 | tee "$LANE/worklogs-this-session" > "$LANE/tasks-closed-this-session"
at 10; stop "$CLOSE"
is "a closed task needs no ack" "" "$(lanes)"

echo "The sweep spares lanes that are merely idle"
setup; seed "$SID"; seed "$SID2"; seed "$SID3"
real_now=$(date +%s)
stamp() { jq -rn --argjson e "$1" '$e | strflocaltime("%Y%m%d%H%M")'; }
touch -t "$(stamp $((real_now - 23*3600)))" "$SESS/$SID/last-active"
touch -t "$(stamp $((real_now - 25*3600)))" "$SESS/$SID2/last-active" "$SESS/$SID3/last-active"
CLAUDE_SWEEP_SKIP_SID="$SID3" run sweep-stale-lanes.sh
is "23h idle stays, 25h goes, the calling session stays" "$SID $SID3" "$(lanes)"

echo
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
