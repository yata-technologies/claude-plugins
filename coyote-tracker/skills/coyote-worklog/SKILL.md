---
name: coyote-worklog
description: >-
  Operating rules for Coyote Tracker worklog capture — when to create tasks and flip
  status, how to compute the canonical Human/AI time split, set phase/activity, handle
  /aw /bk breaks, and close out a session with the 🛑 marker. Applies whenever a Coyote
  Tracker session is running (statusline shows TIMER). Auto-loaded when the coyote-tracker
  plugin is enabled — the consumer repo does NOT need to reference this from its CLAUDE.md.
---

# Coyote Tracker — worklog operating rules

Follow these whenever a Tracker session is live (statusline shows `TIMER`). Timestamps
and the timer are owned by the Tracker hooks — you never run `date` yourself. For the
full mechanism (multi-session lanes, split math, timelines, pitfalls), read
`reference.md` in this skill directory.

## Core principles

1. **Every work session produces a worklog.** Work done with no worklog is a failure.
2. **Compute, never guess.** The `[turn-ts HH:MM:SS <epoch> | session <sid_8> | elapsed …]`
   prepend on each turn gives exact epochs; the split comes from `worklog-split.sh`.
3. **Task before work.** Never start work without a Coyote task — create one first, don't
   reconstruct it afterward.
4. **Bracket every unit of work with two status transitions.** The instant work starts →
   set the task to the **in-progress status**. When the human names an **issue** slug as
   the thing to work on ("let's do COY-449" / 「COY-449やって」) → set **that issue**
   in-progress too, in the same turn, before the first read or edit. The moment a worklog
   wraps the scope (PR merged, requirement delivered, fix verified) → the **same response**
   that proposes the worklog also proposes marking the task and parent issue **closed**.
   One bundled action, never two. Silent in-progress left after completion is the most
   common audit failure.

   **Which call to make** is per-consumer, not per-model-memory: the concrete tool names
   and status strings are `task_update_tool` / `issue_update_tool` / `status_in_progress` /
   `status_closed` in `.claude/coyote-tracker.config`, and are written out as a named table
   in this project's `docs/<key>-worklog-config.md` (scaffolded by `/coyote-tracker:init`).
   Read that table, then make **that** call. On the default backend (Coyote MCP) these are
   `coyote_update_task` / `coyote_update_issue` with `in_progress` and `complete`. The
   Tracker hooks name the configured tool back to you in their reminders, so if a reminder
   names a tool this project does not have, the config is wrong — say so rather than
   skipping the transition.

## The split (BLOCKING — never derive it yourself)

At a worklog moment, get the canonical split:

```
.claude/bin/worklog-split.sh <sid_8>
```

`<sid_8>` is the 8-char session prefix from the latest `[turn-ts …]` prepend — lift it
fresh each time; never reuse an earlier one. Output is tab-separated:
`total <TAB> ai <TAB> human <TAB> ai_HHMMSS <TAB> human_HHMMSS` (column 2 is **AI**, column 3
is **human**). Pass `seconds`, `time_ai_seconds`, `time_human_seconds`, and `start_time`
verbatim. The PreToolUse hook rejects a `coyote_create_worklog` whose split deviates
>60s from canonical, whose values don't sum to `seconds`, or whose `start_time` is absent
or off from the lane's `timer-start`. To override (backfill/sub-window), confirm with the
user, then `touch .claude/sessions/<sid>/worklog-split-override` (one-shot) and retry.
Since 0.14.0 the overridden call is not silent (COY-T869): the hook keeps your split but
stamps `split_source=override`, the provenance, and the lane's measurement
(`canonical_seconds` / `canonical_ai_seconds`), and asks the user to approve the call. The
prompt shows entered vs measured. Expect that prompt even when worklog creates are
allow-listed, and still say in the description why the split was overridden.

**Never pass `agent_session_id`, `agent_source` or `split_source` yourself.** Since 0.12.0 the
same PreToolUse hook stamps the first two (COY-522), and since 0.13.3 `split_source`
(`mechanical`, or `stitched` for a stitched predecessor lane — COY-538 / COY-593), so the
worklog records which agent session produced it and that its split is a measurement. Anything you pass is overwritten, and a hand-written session id would be wrong — use the
one the hook reports, or better, say nothing. They are **write-once** server-side: absent on
create means absent forever. They are provenance, not measurement, so leave them out of the
figures you report to the user.

**Never pass `kind: "ai_autonomous"` from a session a person is in.** That kind (Coyote MCP
≥ 1.37.0) is for runs with **no person in the loop** — a `claude -p` batch, a cron / launchd
job, a scheduled routine. Those rows are stored all-AI and left out of every human total.
Since 0.15.0 the PreToolUse hook injects no split into such a call (COY-650): no split,
no start_time, no `split_source`, no untracked-window deny. It says `split skipped (COY-650), not a failure`,
which is not a bailout, so don't mark that worklog self-reported. Since 0.17.0 it does stamp
`agent_session_id` (this session's full id) and, unless you passed one, `agent_source: "unattended"`
(COY-672), so the run's worklog joins to its session in Manta. The rule above holds here too:
never pass `agent_session_id` yourself, because you cannot know the real id. If the hook says the
id was **not** stamped, leave it out. The worklog is still valid, it just won't join. The hook does not stop an
interactive session from passing it, so this rule is yours to keep. If a person took
part, even only to start the run and watch it, omit `kind` so the measured split goes in.

**Unattended runs (0.16.0, COY-634).** When Claude Code reports the session as unattended
(`CLAUDE_CODE_SESSION_ATTENDED=0`, e.g. `claude -p`) or the launcher sets
`COYOTE_TRACKER_UNATTENDED=1`, the Tracker starts **no timer**: SessionStart says
`unattended run (…) — timer NOT started`, the turn-ts prepend says `unattended run`, the Stop
hook stays silent, and a `create_worklog` **without** `kind: "ai_autonomous"` is denied with
the reason. In such a run: no 🕐 clock, no `/clear` advice, no wrap-up offer. File the run's
work with `kind: "ai_autonomous"`. If a person really is driving a session reported as
unattended, the fix is `COYOTE_TRACKER_UNATTENDED=0` and a restart, not an override.

**If the split warns that a predecessor lane was stitched in**, the session id rotated mid-work
(the CLI relaunched) and the figures now cover both lanes — say so when you report them, and
give the earlier window start rather than this lane's. Nothing to do: the recovery is automatic
since 0.8.0, and no `worklog-split-override` is needed for it.

**When the Tracker is not attached, say so — do not fill the gap.** If the statusline reads
`⚠ TRACKER OFF`, the `[turn-ts …]` prepend says `session MISSING`, or the PreToolUse hook
denies the call for want of a tracking window, there is no measurement to report. Tell the
user in that same response, name the cause the hook gave, and let them decide. A round
50/50 written into `time_ai_seconds` / `time_human_seconds` is not a conservative default:
it is indistinguishable downstream from a measured split, and a single onboarding week of
it moved a whole project's AI-share figures (COY-402). If the user chooses to file anyway,
take the override and write "split is self-reported" into the description.

**If the hook says `split NOT injected`, the worklog went out with your numbers.** Since
0.13.5 the hook still fails open when it cannot build the split (the split script failed,
start_time could not be formatted, jq failed…), but it says so instead of exiting silently
(COY-593 CM-3). The create has already gone ahead with the values you passed and no
provenance. Tell the user in that same response and name the reason the notice gives. Then
update that worklog's description to say the split is self-reported. Do not swap in a round
ratio after the fact.

## Breaks — /:aw and /:bk

Meal/meeting breaks inflate the Human bucket. Bracket them: `/:aw` starts an away interval,
`/:bk` ends it. **Type `/:aw` / `/:bk`** — the `:` narrows slash autocomplete to exactly
`/coyote-tracker:aw` / `/coyote-tracker:bk`; a bare `/aw` misresolves to a different,
unrelated command. Relay the ack verbatim and wait after `/:aw`. **Run `worklog-split.sh`
BEFORE stopping the timer** — stopping removes the lane and destroys the canonical split.

## Phase and activity — always set

Never leave phase/activity blank on a task or worklog. Pull the project's IDs from its
`docs/<key>-worklog-config.md` (scaffolded by `/coyote-tracker:init`); if absent,
use `coyote_list_phases` / `coyote_list_activities`.

## Category — always set, on the ISSUE

Category is decided at **issue** creation, not task creation: a task takes its category from its
parent issue and cannot be given one at create time. So the moment that matters is when principle
#3 ("task before work") makes you spin up a **parent issue** for ad-hoc work — that is where
categories go blank — and a blank one matches no category filter, collapses into the trailing
"No Category" bucket wherever a view groups by Category, and renders its worklogs as
"Uncategorized" on the Timeline.

Unlike phases and activities, do **not** read a list of categories out of
`docs/<key>-worklog-config.md`. Categories are per-project and grow by design, so any table there
is stale — call `coyote_list_categories` and choose from what it returns, following the selection
rule that doc states:

- A category names **which part of the system** the work touches, never what kind of work it is.
  Never `Bug` / `Feature` / `requirement` / `バグ` / `その他`.
- If nothing fits, propose a **new, specific** category instead of widening a broad one. A project
  with a catch-all bucket ends up with everything in it and learns nothing from the field.
- A name absent from the project's master is rejected with a 400 that lists the valid ones, so a
  wrong guess costs one retry. **A blank is accepted silently** — that is the failure to avoid.

## Closing the session

Emit `🛑 Session closed.` on its own line (line-anchored regex
`^🛑 Session closed\.[[:space:]]*$` — no leading text, no quotes) when **both** hold:
(1) the closing worklog is recorded for a meaningful unit of work, and (2) the human
signalled wind-down. If only (1), proactively ask "Wrap and stop the timer?" in the same
response that confirms the log — don't recap and pause. Include a `🕐 HH:MM:SS` stop line
and tell the user to run `/clear` (preferred) or `/exit` — the marker leaves the session
untracked.

**Close-out gate (COY-183):** if a worklog was logged this session for a task not marked
complete/cancelled, the Stop hook BLOCKS the close and keeps the timer running. Either
propose the pending closes (the configured task + parent issue update calls; the gate
message names them) and re-emit the marker, or for genuine multi-session work run
`.claude/bin/carry-over-ack.sh <sid_8> "<reason>"` then re-emit.

## Backend

Every backend-specific identifier lives in `.claude/coyote-tracker.config`, and every
default there is Coyote MCP's value — nothing is hardcoded to one tracker. Worklog writes
go to `backend_tool` (default `mcp__coyote__coyote_create_worklog`); the status
transitions in principle #4 go to `task_create_tool` / `task_update_tool` /
`issue_update_tool` with the `status_not_started` / `status_in_progress` / `status_closed`
vocabulary. A consumer on another backend overrides only the keys that differ.

> Script paths above use `.claude/bin/<script>.sh` — under the plugin edition these are
> thin consumer-repo wrappers that delegate to `${CLAUDE_PLUGIN_ROOT}/bin/<script>.sh`
> (see the plugin README / PORTING.md §4). The invocation the model types is unchanged.
