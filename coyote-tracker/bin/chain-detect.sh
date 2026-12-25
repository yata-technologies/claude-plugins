#!/bin/bash
# chain-detect.sh <session_id> — record the lane this session most likely continues (COY-402).
#
# Mode 3 of COY-402: the hooks stay alive but the lane IDENTITY moves. The session
# id rotates mid-work — the CLI is relaunched after a crash, a closed terminal, a
# sleeping laptop — and the accumulated turn-log is stranded on the previous lane
# while a fresh, empty window starts. Nothing is broken; the timer just restarts at
# zero, so a worklog covering the real stretch of work has to be rebuilt by hand.
# Three worklogs did exactly that via worklog-split-override, correctly and
# mechanically, but only because that author knew the escape hatch existed.
#
# This script runs at SessionStart when a FRESH window is minted, and writes
#   LANE/chain-predecessor  = "<peer_sid> <peer_last_active_mtime>"
# when it finds exactly one plausible predecessor. worklog-split.sh reads the
# marker and stitches the two turn-logs — see the liveness rule below.
#
# THE HARD PART is that concurrent sessions in one repo are supported and normal.
# Adopting a live peer's turn-log would double-count its time into someone else's
# worklog — a worse defect than the one being fixed. Silence proves nothing here:
# `last-active` is only touched at the start and end of a turn, so a session deep
# in a long turn is as quiet as a dead one (COY-768; this comment used to claim
# the opposite). What decides is whether the peer's Claude Code process still
# exists (tracker-liveness.sh):
#   live    — a concurrent session. Not a candidate.
#   ended   — nominated. worklog-split.sh re-checks before adopting, because the
#             peer may be resumed in the meantime.
#   unknown — no usable record (a lane from Tracker < 0.18.0, another host or
#             container). Never adopted; reported so the user can decide.
#
# A peer that already filed a worklog is skipped too: its window is in that
# worklog, and stitching would count it a second time.
#
# Ambiguity is never resolved by guessing: two or more candidates print a note and
# write nothing.
#
# Window: CLAUDE_CHAIN_WINDOW_MIN (default 15) minutes of peer idleness at detection
# time. Wider than a relaunch takes, narrower than a break.
set -uo pipefail

sid="${1:-}"
[ -n "$sid" ] || { echo "usage: chain-detect.sh <session_id>" >&2; exit 1; }

DIR="${CLAUDE_PROJECT_DIR:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}/.claude"

# Lane state is per-REPO, not per-worktree: `sessions/` is gitignored, so a
# worktree created mid-session holds no copy, and anchoring on this checkout's
# root makes the scripts disagree about where the lane lives — then forks a
# second, empty one and resets the timer (COY-518). Scaffolding ($DIR) stays
# per-checkout; only lane state moves.
_tracker_paths="$(dirname "${BASH_SOURCE[0]}")/tracker-paths.sh"
if [ -r "$_tracker_paths" ]; then
  . "$_tracker_paths"
else
  # Never let a missing helper resolve state to `/.claude` — that would put
  # lanes outside the repo entirely, which is a worse version of the bug this
  # replaced. Fall back to the old per-checkout root instead (COY-518).
  tracker_state_root() {
    printf '%s' "${CLAUDE_PROJECT_DIR:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
  }
fi
STATE_DIR="$(tracker_state_root "$sid")/.claude"
_tracker_liveness="$(dirname "${BASH_SOURCE[0]}")/tracker-liveness.sh"
if [ -r "$_tracker_liveness" ]; then
  . "$_tracker_liveness"
else
  # Without the helper nothing can be proven ended, so nothing is adopted.
  tracker_lane_liveness() { printf unknown; }
fi
SESSIONS="$STATE_DIR/sessions"
LANE="$SESSIONS/$sid"
[ -d "$SESSIONS" ] || exit 0

WINDOW_MIN="${CLAUDE_CHAIN_WINDOW_MIN:-15}"
# Floor as well as ceiling: a peer touched seconds ago is most likely a session the
# user just closed on purpose, not one this session continues.
MIN_QUIET_S="${CLAUDE_CHAIN_MIN_QUIET_S:-45}"

# mtime in epoch seconds, GNU stat then BSD stat.
mtime_of() {
  stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || true
}

now=$(date +%s)
cutoff=$(( now - WINDOW_MIN * 60 ))
quiet_floor=$(( now - MIN_QUIET_S ))

candidates=()
verdict=""
shopt -s nullglob
for peer in "$SESSIONS"/*/; do
  peer_id=$(basename "$peer")
  [ "$peer_id" = "$sid" ] && continue
  # A predecessor must carry real tracked work: a window, and at least one turn.
  [ -f "${peer}timer-start" ] || continue
  [ -s "${peer}turn-log" ]    || continue
  # Already in a filed worklog — another session's (stitched) or the peer's own.
  [ -f "${peer}chain-consumed" ] && continue
  [ -s "${peer}worklogs-this-session" ] && continue
  ref="${peer}last-active"; [ -f "$ref" ] || ref="$peer"
  m=$(mtime_of "$ref")
  [ -n "$m" ] || continue
  [ "$m" -ge "$cutoff" ] || continue
  [ "$m" -le "$quiet_floor" ] || continue
  v=$(tracker_lane_liveness "${peer%/}")
  [ "$v" = "live" ] && continue
  verdict="$v"   # only read when there is exactly one candidate
  candidates+=("$peer_id $m")
done
shopt -u nullglob

case "${#candidates[@]}" in
  0)
    exit 0
    ;;
  1)
    peer_id="${candidates[0]%% *}"
    if [ "$verdict" != "ended" ]; then
      printf 'Coyote Tracker: session %s went quiet recently, but whether it has ended cannot be determined, so its time was NOT adopted (COY-768). Ask the user: if it is still running, ignore this. If it ended and this session continues it, get its split with `.claude/bin/worklog-split.sh %s` and combine the two with a worklog-split-override.\n' \
        "${peer_id:0:8}" "${peer_id:0:8}"
      exit 0
    fi
    printf '%s\n' "${candidates[0]}" > "$LANE/chain-predecessor"
    peer_start=$(cat "$SESSIONS/$peer_id/timer-start" 2>/dev/null || echo "$now")
    mins=$(( (now - peer_start) / 60 ))
    printf 'Coyote Tracker: this looks like a continuation of session %s, whose Claude Code process has ended with ~%dm of tracked time on it. Its turn-log will be stitched into this session'"'"'s split automatically — no worklog-split-override needed. If that session is resumed before then, nothing is adopted (its process is re-checked at split time).\n' \
      "${peer_id:0:8}" "$mins"
    ;;
  *)
    # More than one quiet peer: which one this session continues is not knowable
    # from here, and picking wrong misattributes someone else's hours.
    list=""
    for c in "${candidates[@]}"; do list="$list ${c:0:8}"; done
    printf 'Coyote Tracker: %d recently-quiet session lanes exist (%s ) — cannot tell which, if any, this session continues, so none was adopted. If this session continues one of them, get its split with `.claude/bin/worklog-split.sh <its_sid_8>` before it is swept.\n' \
      "${#candidates[@]}" "$list"
    ;;
esac
exit 0
