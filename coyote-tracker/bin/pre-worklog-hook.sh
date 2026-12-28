#!/bin/bash
# PreToolUse hook for mcp__coyote__coyote_create_worklog (COY-133 / COY-134 / COY-396).
#
# AUTHORITATIVE INJECTOR (COY-396). Instead of gating the call and bouncing it
# back when the agent's numbers are stale (which forced a second
# worklog-split.sh run + a retry on every close), this hook now COMPUTES the
# canonical AI/Human split and start_time from the calling session's lane at the
# instant of the call — the freshest possible moment — and REWRITES the tool
# input via `updatedInput` before the tool runs. The agent no longer computes
# or passes the split at all: it calls coyote_create_worklog with the
# descriptive fields (and any placeholder seconds/start_time the schema
# requires), and this hook overwrites seconds / time_ai_seconds /
# time_human_seconds / start_time with the mechanical truth.
#
# This is strictly MORE mechanical than the old gate — the recorded split can no
# longer be wrong — while eliminating the double worklog-split.sh call and the
# block/retry round-trip during session close.
#
# Provenance (COY-522). The same rewrite also stamps agent_session_id (this
# lane's session id) and agent_source, so a worklog can be cross-referenced
# against the CLI session that produced it. Without them a Tracker-recorded
# worklog is indistinguishable in the DB from one typed into the web form.
# Both are write-once server-side, so this is the only chance to set them.
#
# ⚠️ These two keys REQUIRE Coyote MCP >= 1.31.0. The MCP's validateArgs
# rejects unknown parameters rather than ignoring them, so an older client
# receiving them fails the worklog create outright — loudly, and with a message
# that does not say "upgrade". Nothing in the Worker enforces this: the 426
# floor (MIN_MCP_VERSION) is 1.11.0 and was deliberately NOT raised, because it
# applies to every coy_ client including several that never run this plugin
# (COY-T745 holds that decision and the census behind it).
#
# What makes it safe is update ordering, not a gate: the MCP respawns on every
# Claude Code start via `npx -y ...@latest`, while this plugin's self-update
# downloads on session start and applies only at the NEXT session. A session
# running this code therefore always has an MCP that respawned at least as
# recently — and 1.31.0 published before this shipped. The gap is non-npx
# installs (pinned, or a local checkout) and very long-lived sessions.
#
# So: if you add a field here, check the MCP accepts it in a version the fleet
# already has. Do not assume unknown fields are ignored anywhere in this chain.
#
# Split provenance (COY-538 / COY-593). The rewrite also stamps split_source —
# `mechanical` for this lane's own window, `stitched` when worklog-split.sh
# adopted a predecessor lane after a session-id rotation (COY-402). Without it
# the Worker stores NULL for every Tracker-measured row (agent_source present,
# split_source absent reads as "a Tracker that predates the field"), so the
# Insights "Measured" share was structurally 0% from COY-538 until 0.13.3.
# split_source requires Coyote MCP >= 1.33.0; the same update-ordering argument
# as above applies (1.33.0 published 2026-09, well before this shipped).
#
# Passthrough (agent's own split honored, no split injection):
#   - override marker present ($LANE/worklog-split-override) — explicit human
#     override for a backfill / sub-window record. One-shot: deleted on
#     consumption so the next call re-engages injection.
#   - the injection cannot be built for any reason (worklog-split.sh fails or
#     returns nothing usable, start_time cannot be formatted, jq fails) — fail
#     open, never block a log. But NOT silently (COY-593 CM-3): every such
#     bailout goes through `bail`, which emits additionalContext naming the
#     reason, so Claude tells the user and marks the split as self-reported.
#     Before CM-3 these were bare `|| exit 0`s, and on macOS one of them (the
#     GNU-only `date -d`) skipped injection on every worklog for four months
#     without anyone seeing it.
#
#   The override path keeps the agent's split but DOES stamp provenance —
#   split_source=override, agent_*, and the lane's measurement as canonical_*
#   (COY-T869) — under permissionDecision "ask", so the call still reaches a
#   human rather than being newly auto-approved. The fail-open path stamps
#   nothing: those worklogs land with NULL provenance (split_source=manual),
#   which consumers must already tolerate (see the ambiguity note in COY-522).
#
# Denied (COY-402):
#   - untracked window — no timer-start or no turn-log in the lane. There is no
#     canonical answer to inject, so the call would record the agent's estimate
#     as if it were measured. The deny message routes the author to the override
#     marker above, which is the same escape hatch, only spoken out loud.
#   - unattended run (COY-634) without kind=ai_autonomous — `claude -p`, cron,
#     launchd (see tracker-unattended.sh). No person, so no human share; the
#     deny tells the run to retry as kind=ai_autonomous. Checked after the
#     override marker, before the untracked-window deny.
#
# The canonical start (COY-206) is the lane's timer-start rendered in the
# recorder's local time. Injecting it here means the agent can omit or
# placeholder start_time and still get the correct value.
set -uo pipefail

DIR="${CLAUDE_PROJECT_DIR:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}/.claude"
# Lane state lives under $STATE_DIR, resolved by tracker-paths.sh (COY-518);
# $DIR is this checkout, for scaffolding and config only. Sibling scripts
# resolve from the plugin install dir under the plugin edition (COY-342),
# falling back to $DIR/bin for the legacy copy-edition layout.
BIN_DIR="${CLAUDE_PLUGIN_ROOT:-$DIR}/bin"

# Worklog backend is configurable (COY-342 / COY-T480). The hook matcher is now
# broad (mcp__.*), so this script self-filters to the configured backend tool.
# Default is Coyote MCP; a consumer can point at another worklog backend via
# backend_tool in ${CLAUDE_PROJECT_DIR}/.claude/coyote-tracker.config.
# NOTE: only the tool-name gate is swapped here — the split/start_time
# injection below still reads/writes Coyote MCP tool_input field names
# (seconds/time_ai_seconds/time_human_seconds/start_time, and since COY-522
# agent_session_id/agent_source). A non-Coyote backend with different param
# names needs a field-mapping layer (out of scope for T480).
TRACKER_CONFIG="$DIR/coyote-tracker.config"
if [ -r "$BIN_DIR/tracker-config.sh" ]; then
  . "$BIN_DIR/tracker-config.sh"
else
  # Defensive: a partially-installed plugin tree must not break the session.
  # Fall back to defaults-only lookups rather than emitting garbled reminders.
  tracker_cfg() { printf '%s' "${2-}"; }
  tracker_tool_label() { printf '%s' "${1##*__}"; }
  tracker_status_matches() { case ",${2// /}," in *",$1,"*) return 0;; *) return 1;; esac; }
fi
backend_tool=$(tracker_cfg backend_tool "mcp__coyote__coyote_create_worklog")
# COY-522: what to record as the worklog's producer. The value names the tool
# that recorded it, not the model and not the MCP client, so a fork under
# another name can say so without patching this script.
agent_source=$(tracker_cfg agent_source "coyote-tracker")

input=$(cat)
sid=""

# bail <reason> — fail open, but out loud (COY-593 CM-3).
#
# Used for every bailout taken AFTER the call is known to be a worklog create.
# The worklog still goes ahead with the agent's own values; what changes is
# that Claude is told so, in the same register as tracker_preflight_block: name
# the cause, state the consequence, give the action.
#
# The output carries additionalContext ONLY — no permissionDecision and no
# updatedInput — so the call keeps going through the normal permission flow,
# exactly as the old silent `exit 0` did. Emitting "allow" here would newly
# auto-approve calls on a path that is, by definition, already off the rails.
#
# Deliberately jq-free: one of the bailouts IS a jq failure, and a notice that
# needs jq to say "jq failed" says nothing. That is why <reason> must be a
# static string from this file with no double quotes or backslashes — it is
# spliced into the JSON as-is. The session-id prefix is filtered to
# [A-Za-z0-9-] for the same reason.
bail() {
  local reason="$1" sid8="${sid:0:8}"
  sid8="${sid8//[!A-Za-z0-9-]/}"
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"%s"}}' \
    "⚠️ Coyote Tracker (${sid8:-no-session}): split NOT injected — ${reason}. This worklog is being filed with the seconds / time_ai_seconds / time_human_seconds / start_time YOU passed, not a measured split, and without provenance (no agent_session_id / agent_source / split_source, so the server records it as split_source=manual). Do this: (1) tell the user plainly that the Tracker did not inject the split for this worklog, and name the reason above; (2) once the create returns, update that worklog's description to say the split is self-reported (cause: ${reason}). Do not invent a round ratio (50/50) to fill the gap."
  exit 0
}

# autonomous_passthrough <why> — the 0.15.0 behaviour, now only a fallback.
# jq-free for the same reason as `bail`: <why> must be a static string from
# this file (spliced into the JSON as-is).
autonomous_passthrough() {
  local sid8="${sid:0:8}"
  sid8="${sid8//[!A-Za-z0-9-]/}"
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"%s"}}' \
    "Coyote Tracker (${sid8:-no-session}): kind=ai_autonomous — split skipped (COY-650), not a failure. An AI-only run has no human share: the server stores it all-AI (time_human_seconds = 0, split_source=autonomous) and leaves it out of every human total. agent_session_id was NOT stamped ($1), so this worklog will not join to its session in Manta (COY-672); do not fill agent_session_id in yourself. This session's lane is untouched. Only use kind=ai_autonomous for a run with no person in the loop; if a person took part, retry without kind so the measured split is injected."
  exit 0
}

# No jq (COY-786). Every check below parses the payload with jq, so without it the
# tool name read as empty and this hook took the "not my tool" exit: a worklog went
# out with the agent's own numbers and nothing said so. Match the raw payload
# instead. A tool_name quoted inside another field has escaped quotes, so it cannot
# match.
if ! command -v jq >/dev/null 2>&1; then
  re="\"tool_name\"[[:space:]]*:[[:space:]]*\"${backend_tool}\""
  [[ "$input" =~ $re ]] || exit 0
  re='"kind"[[:space:]]*:[[:space:]]*"ai_autonomous"'
  [[ "$input" =~ $re ]] && autonomous_passthrough "jq is not installed"
  bail "jq is not installed, so the hook cannot read its input (install jq, then restart the session)"
fi

tool=$(printf '%s' "$input" | jq -r '.tool_name // ""')
[ "$tool" = "$backend_tool" ] || exit 0

sid=$(printf '%s' "$input" | jq -r '.session_id // ""' 2>/dev/null || true)

# AI-only run (COY-650). A worklog created with kind=ai_autonomous records a run
# with no person in the loop — a `claude -p` batch, cron / launchd job or
# scheduled routine. It has no human share by definition: Coyote MCP >= 1.37.0
# rejects it when time_human_seconds is non-zero, and the Worker stores it
# all-AI (split_source=autonomous). Injecting this lane's measured split would
# therefore make every such call fail in any repo with the Tracker installed —
# which is exactly what happens to a headless run, because SessionStart opens a
# lane for it like any other session.
#
# So: no split, no start_time, no split_source, no untracked-window deny, and
# the override marker is NOT consumed — it belongs to the next human worklog.
# Checked before the session_id guard: nothing here needs the lane.
#
# What IS stamped (COY-672) is the session id. Accurate per-session token usage
# lives in Manta (`session.id`, COY-669) and joins through agent_session_id, and
# this hook is the only party that knows the real id — the model cannot, and a
# guessed or shortened one is worse than none (COY-533). 0.15.0 passed these
# calls through verbatim, so 0 of 761 OPW routine worklogs carried an id.
#   - agent_session_id: always this hook's session_id, overwriting anything the
#     agent passed. Only a full 36-char id is sent; with anything else the call
#     goes out verbatim, as in 0.15.0 (`autonomous_passthrough`).
#   - agent_source: kept if the agent passed one, else `unattended` — the value
#     the Worker names for an unattended run (worklog-kind.ts). NOT
#     coyote-tracker: the Tracker measured nothing here. The Worker rejects an
#     id without a source (worklog-provenance.ts) and replaces either value with
#     claude-code-cloud for a Profile token, so the id is never orphaned.
#
# Version coupling: both keys need Coyote MCP >= 1.31.0, and `kind` itself
# needs >= 1.37.0 — any client that accepts this call accepts them too.
#
# permissionDecision "allow", as in the measured-split rewrite below: an
# updatedInput needs a decision, "ask" would stall a run with nobody to ask, and
# the call is the agent's own create plus two provenance keys. The hook cannot
# tell an interactive session from a headless one; the coyote-worklog skill
# carries the rule that interactive sessions never pass kind=ai_autonomous.
kind=$(printf '%s' "$input" | jq -r '.tool_input.kind // ""' 2>/dev/null || true)
if [ "$kind" = "ai_autonomous" ]; then
  sid8="${sid:0:8}"
  sid8="${sid8//[!A-Za-z0-9-]/}"
  [[ "$sid" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]] \
    || autonomous_passthrough "the hook payload carried no full 36-character session_id"
  out=$(printf '%s' "$input" | jq -c --arg agentsid "$sid" --arg sid8 "$sid8" '
    .tool_input as $ti |
    (($ti.agent_source // "") | tostring | gsub("^\\s+|\\s+$"; "")) as $given |
    (if $given != "" then $given else "unattended" end) as $src | {
      hookSpecificOutput: {
        hookEventName: "PreToolUse",
        permissionDecision: "allow",
        updatedInput: ($ti + {agent_session_id: $agentsid, agent_source: $src}),
        additionalContext: "Coyote Tracker (\($sid8)): kind=ai_autonomous — split skipped (COY-650), not a failure. An AI-only run has no human share: the server stores it all-AI (time_human_seconds = 0, split_source=autonomous) and leaves it out of every human total. Session provenance was injected (agent_session_id=\($agentsid), agent_source=\($src); COY-672) so the worklog joins to this session in Manta — do not pass agent_session_id yourself. No split was injected and this session'"'"'s lane is untouched. Only use kind=ai_autonomous for a run with no person in the loop; if a person took part, retry without kind so the measured split is injected."
      }
    }' 2>/dev/null) || autonomous_passthrough "jq failed building the rewrite"
  [ -n "$out" ] || autonomous_passthrough "the rewrite came out empty"
  printf '%s' "$out"
  exit 0
fi

if [ -z "$sid" ]; then
  cat >&2 <<EOF
session_id absent from PreToolUse JSON — cannot resolve the lane to inject the canonical worklog split.
This should not happen in normal use. If it does, verify the split manually with:
  \$CLAUDE_PROJECT_DIR/.claude/bin/worklog-split.sh <session_id>
EOF
  exit 2
fi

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
LANE="$STATE_DIR/sessions/$sid"

# note_chain_pending — after a split run, record which predecessor lane it stitched
# in, if any (worklog-split.sh keeps chain-predecessor only when it adopted it).
# post-worklog-hook.sh turns this into the peer's chain-consumed once the create has
# gone through, so a declined or failed create never uses the peer up (COY-768).
note_chain_pending() {
  local peer=""
  [ -f "$LANE/chain-predecessor" ] && read -r peer _ < "$LANE/chain-predecessor"
  if [ -n "$peer" ]; then
    printf '%s\n' "$peer" > "$LANE/chain-pending"
  else
    rm -f "$LANE/chain-pending"
  fi
}

# Explicit human override (backfill, sub-window) — honor the agent's values.
# One-shot: consume the marker so the next call re-engages injection.
#
# The split is left alone, but the row now says it was overridden (COY-T869):
# split_source=override plus provenance, and — when the lane has a window — the
# lane's measurement as canonical_seconds / canonical_ai_seconds, so the gap
# between what was entered and what was measured is a column comparison
# downstream (COY-538). Without this every override landed as
# split_source=manual with no measurement, indistinguishable from the web form.
#
# The decision is "ask", not "allow". An updatedInput needs a decision, and
# "allow" would newly auto-approve a call this path used to leave to the normal
# permission flow — on the one path where the figures are, by definition, not
# the measured ones. "ask" keeps a human in front of it, and the prompt shows
# entered vs measured, which is the comparison the human is approving.
#
# With no window (the untracked-deny's escape hatch) nothing was measured, so
# the canonical pair is omitted — the Worker takes both halves or neither.
# The measurement is best-effort: if worklog-split.sh fails, the override still
# goes out as `override`, just without canonical_*.
if [ -f "$LANE/worklog-split-override" ]; then
  rm -f "$LANE/worklog-split-override"
  ov_ai="" ov_human=""
  if [ -f "$LANE/timer-start" ] && [ -f "$LANE/turn-log" ]; then
    ov_out=$("$BIN_DIR/worklog-split.sh" "$sid" 2>/dev/null || true)
    note_chain_pending
    IFS=$'\t' read -r _ ov_ai ov_human _ <<< "$ov_out"
    # Both halves must be integers, or neither is sent.
    case "${ov_ai:-}"    in ''|*[!0-9]*) ov_ai="" ;; esac
    case "${ov_human:-}" in ''|*[!0-9]*) ov_ai="" ;; esac
  fi
  if [ -n "$ov_ai" ]; then ov_cs=$(( ov_ai + ov_human )); else ov_cs=""; fi
  out=$(printf '%s' "$input" | jq -c \
    --arg sid8 "${sid:0:8}" \
    --arg agentsid "$sid" \
    --arg agentsrc "$agent_source" \
    --arg cs "$ov_cs" \
    --arg cai "$ov_ai" \
    '.tool_input as $ti |
     (if $cs != "" then {canonical_seconds: ($cs | tonumber), canonical_ai_seconds: ($cai | tonumber)} else {} end) as $canon |
     ($ti.time_ai_seconds // "?" | tostring) as $eai |
     ($ti.time_human_seconds // "?" | tostring) as $ehu |
     (if $cs != "" then "measured AI \($cai)s of \($cs)s" else "nothing measured (no tracking window)" end) as $meas | {
       hookSpecificOutput: {
         hookEventName: "PreToolUse",
         permissionDecision: "ask",
         permissionDecisionReason: "Coyote Tracker (\($sid8)): worklog-split-override — this worklog is filed with the split YOU entered (AI \($eai)s / Human \($ehu)s), not the measured one (\($meas)). It will be stored as split_source=override.",
         updatedInput: ($ti + {
           agent_session_id: $agentsid,
           agent_source: $agentsrc,
           split_source: "override"
         } + $canon),
         additionalContext: "Coyote Tracker (\($sid8)): override consumed — your own seconds / time_ai_seconds / time_human_seconds / start_time are kept. Provenance was injected (agent_source=\($agentsrc), agent_session_id=\($agentsid), split_source=override\(if $cs != "" then ", canonical_seconds=\($cs), canonical_ai_seconds=\($cai)" else "" end)) — do not pass any of them yourself. The human is asked to approve this call. Say in the worklog description why the split was overridden."
       }
     }' 2>/dev/null) || bail "override marker consumed, but the override provenance could not be built (jq failed)"
  [ -n "$out" ] || bail "override marker consumed, but the override provenance came out empty"
  printf '%s' "$out"
  exit 0
fi

# Unattended run without kind=ai_autonomous (COY-634). SessionStart opened no
# window for this run on purpose, so the untracked-window deny below would fire
# anyway — but its remedy (tell the user, have them accept an estimate, touch
# the override marker) assumes a person who isn't there. Name the real fix:
# this run's worklog is an AI-only one. A run that really must file a human
# worklog still has the override marker above.
_tracker_unattended="$(dirname "${BASH_SOURCE[0]}")/tracker-unattended.sh"
if [ -r "$_tracker_unattended" ]; then
  . "$_tracker_unattended"
  if unattended=$(tracker_unattended_reason); then
    deny=$(jq -cn --arg sid8 "${sid:0:8}" --arg why "$unattended" --arg kind "${kind:-}" '
      {hookSpecificOutput: {
         hookEventName: "PreToolUse",
         permissionDecision: "deny",
         permissionDecisionReason: (
           "Coyote Tracker (\($sid8)): this is an unattended run (\($why)), so no Human/AI split is measured and a worklog "
           + (if $kind == "" then "without kind" else "with kind=\($kind)" end)
           + " would record a human share that never happened (COY-634).\n\n"
           + "Retry the same call with kind: \"ai_autonomous\" (Coyote MCP >= 1.37.0). Omit time_human_seconds (it must be 0 or absent); "
           + "the server stores the run all-AI and keeps it out of every human total. "
           + "If a person is actually driving this session, set COYOTE_TRACKER_UNATTENDED=0 and restart it instead."
         )
       }}' 2>/dev/null) || bail "unattended run without kind=ai_autonomous, and the deny that should have stopped this call could not be rendered (jq failed)"
    [ -n "$deny" ] || bail "unattended run without kind=ai_autonomous, and the deny that should have stopped this call came out empty"
    printf '%s' "$deny"
    exit 0
  fi
fi

# Untracked window — no lane state, so there is nothing canonical to inject.
#
# This used to pass through silently, and that silence is the whole of COY-402:
# the agent's own numbers went to the API unchallenged, and 32 worklogs were
# recorded with a blanket self-reported ratio that reads, downstream, exactly
# like a measured one. Deny instead. Not to forbid the worklog — the override
# marker two blocks up still takes it — but to force the fallback to be a
# deliberate, stated act rather than the default that happens when nobody looks.
if [ ! -f "$LANE/timer-start" ] || [ ! -f "$LANE/turn-log" ]; then
  deny=$(jq -cn --arg sid "$sid" --arg sid8 "${sid:0:8}" '
    {hookSpecificOutput: {
       hookEventName: "PreToolUse",
       permissionDecision: "deny",
       permissionDecisionReason: (
         "Coyote Tracker: session lane \($sid8) has no tracking window (no timer-start / turn-log), "
         + "so there is NO mechanical Human/AI split to inject and the values in this call are your own estimate. "
         + "Recording that silently is the failure this gate exists to stop (COY-402).\n\n"
         + "Do this instead:\n"
         + "1. Tell the user the Tracker is not attached for this session and that any split filed now is an estimate, not a measurement.\n"
         + "2. Only if they accept that, run (one command per Bash call, no chaining):\n"
         + "     mkdir -p .claude/sessions/\($sid)\n"
         + "     touch .claude/sessions/\($sid)/worklog-split-override\n"
         + "   then retry this call — and say in the worklog description that the split is self-reported.\n"
         + "The marker is one-shot: it is consumed by the retry, so the next worklog is gated again."
       )
     }}' 2>/dev/null) || bail "no tracking window for this lane (no timer-start / turn-log), and the deny that should have stopped this call could not be rendered (jq failed)"
  [ -n "$deny" ] || bail "no tracking window for this lane (no timer-start / turn-log), and the deny that should have stopped this call came out empty"
  printf '%s' "$deny"
  exit 0
fi

# Canonical split at call time. Fail open — never block a worklog if the split
# script hiccups.
split_err=$(mktemp "${TMPDIR:-/tmp}/coyote-split-err-XXXXXX")
split_out=$("$BIN_DIR/worklog-split.sh" "$sid" 2>"$split_err") || { rm -f "$split_err"; bail "worklog-split.sh exited non-zero"; }
note_chain_pending
# Surface how the engine resolved an irregular turn-log (turns with no AI_END,
# an away closed by a prompt instead of `bk`, or a broken invariant) rather
# than discarding it: these are exactly the sessions whose split an author
# would otherwise second-guess and override by hand (COY-537), and subagent
# time credited to AI so the figures can be explained (COY-562). Whether another
# session's lane was stitched in, or refused, belongs here for the same reason: it
# is the last chance to catch a wrong one before it is filed (COY-402 / COY-768).
engine_note=$(grep -E 'INVARIANT|COY-402|COY-537|COY-562|COY-768' "$split_err" | sed -E 's/^\[worklog-split\] (WARNING|NOTE): //' | tr '\n' ' ' || true)
rm -f "$split_err"
IFS=$'\t' read -r exp_total exp_ai exp_human _ai_fmt _human_fmt exp_auto exp_start <<< "$split_out"
[ -n "${exp_ai:-}" ] && [ -n "${exp_human:-}" ] || bail "worklog-split.sh returned no AI / Human figures"
exp_auto="${exp_auto:-0}"
# Every figure below goes through $(( )) and --argjson. A non-integer would
# either trip `set -u` in the arithmetic (exit 1, no notice) or fail jq, so
# check once, here, and say which.
for _n in "$exp_ai" "$exp_human" "$exp_auto"; do
  case "$_n" in ''|*[!0-9]*) bail "worklog-split.sh returned a non-integer figure" ;; esac
done

# seconds is set to the split's own sum so the injected triple is always
# internally consistent (ai + human == seconds), regardless of the rare
# away/AI-overlap clamp edge where the script's total can diverge by a few
# seconds. The additionalContext still surfaces the raw total.
inj_seconds=$(( exp_ai + exp_human ))

# Canonical start_time = the split's EFFECTIVE window start in the recorder's local
# time (COY-206). Read from the split rather than the lane file, because a stitched
# predecessor lane moves the start earlier than this lane's own timer-start (COY-402)
# — taking it from the file would pair a two-lane duration with a one-lane start.
timer_epoch="${exp_start:-}"
[ -n "$timer_epoch" ] || timer_epoch=$(cat "$LANE/timer-start" 2>/dev/null || true)
[ -n "$timer_epoch" ] || bail "no window start (the split gave none and the lane timer-start is empty)"
# Formatted with jq, NOT `date -d @<epoch>`: -d is GNU-only, BSD date on macOS
# rejects it, and the bare `|| exit 0` that used to follow then silently skipped
# the whole injection — no split, no provenance — on every Mac (COY-593 CM-1).
# strflocaltime honours TZ exactly as date does, and jq is already required.
canon_start=$(jq -rn --argjson e "$timer_epoch" '$e | strflocaltime("%H:%M:%S")' 2>/dev/null || true)
[ -n "$canon_start" ] || bail "could not format start_time from the window start epoch"

sid_short="${sid:0:8}"

# Split provenance (COY-538). The split's effective start differs from this
# lane's own timer-start only when a predecessor lane was stitched in (COY-402),
# so the comparison is the stitch signal — no need to parse the stderr warning.
lane_start=$(cat "$LANE/timer-start" 2>/dev/null || true)
split_source=mechanical
[ -n "${exp_start:-}" ] && [ -n "$lane_start" ] && [ "$exp_start" != "$lane_start" ] && split_source=stitched

# Rewrite tool_input: merge the four canonical fields (plus provenance) over the agent-supplied
# input. Building updatedInput from the FULL original tool_input (rather than
# only the overwritten keys) is safe under both merge and replace semantics —
# task_slug / description / activity_id / date etc. are preserved verbatim.
out=$(printf '%s' "$input" | jq -c \
  --argjson sec "$inj_seconds" \
  --argjson ai "$exp_ai" \
  --argjson hu "$exp_human" \
  --arg st "$canon_start" \
  --arg total "$exp_total" \
  --argjson auto "$exp_auto" \
  --arg sidshort "$sid_short" \
  --arg agentsid "$sid" \
  --arg agentsrc "$agent_source" \
  --arg splitsrc "$split_source" \
  --arg engnote "$engine_note" \
  '.tool_input as $ti |
   (if $auto > 0 then " ⚠️ Auto-away: \($auto)s of idle time was reclassified out of Human by the idle cap — the timer was preserved (no /clear, and no /bk since no /aw was ever opened). Tell the human plainly that this idle stretch was excluded from Human time; if it was actually working time, they can re-log with an explicit worklog-split-override." else "" end) as $autonote |
   (if $engnote != "" then " ⚠️ Split engine: \($engnote)Tell the human how these were resolved in one line." else "" end) as $engnote | {
     hookSpecificOutput: {
       hookEventName: "PreToolUse",
       permissionDecision: "allow",
       updatedInput: ($ti + {
         seconds: $sec,
         time_ai_seconds: $ai,
         time_human_seconds: $hu,
         start_time: $st,
         agent_session_id: $agentsid,
         agent_source: $agentsrc,
         split_source: $splitsrc
       }),
       additionalContext: ("Coyote Tracker (\($sidshort)): canonical split injected by pre-worklog-hook — seconds=\($sec), time_ai_seconds=\($ai), time_human_seconds=\($hu), start_time=\($st) (raw window total=\($total)s). Report THESE figures to the human in your closing message. Do NOT run worklog-split.sh — the hook is the source of truth for this session'"'"'s lane. Provenance was injected too (agent_source=\($agentsrc), agent_session_id=\($agentsid), split_source=\($splitsrc)) — do not pass any of them yourself, and do not report them as part of the split.\($autonote)\($engnote)")
     }
   }' 2>/dev/null) || bail "the rewritten tool input could not be built (jq failed)"

# Emit the rewrite (stdout JSON + exit 0). If jq produced nothing, fail open,
# out loud.
[ -n "$out" ] || bail "the rewritten tool input came out empty"
printf '%s' "$out"
exit 0
