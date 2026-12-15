#!/bin/bash
# tracker-unattended.sh — is there a person in this session? (COY-634)
#
# Sourced by the hooks. A run with no person in the loop — `claude -p`, a cron /
# launchd job, a scheduled routine — has no human time to measure, so the
# Tracker must not open a timer window for it (SessionStart), must not tell it
# to stop and ask a user to /clear (UserPromptSubmit), and must not let it file
# a worklog with a measured-looking split (PreToolUse). Its work is recorded as
# kind=ai_autonomous instead, which the pre-worklog hook passes through untouched
# (COY-650).
#
# Signals, strongest first:
#   1. COYOTE_TRACKER_UNATTENDED — explicit, set by whoever launches the run.
#      1/true/yes → unattended; 0/false/no → attended, overriding everything
#      below (the escape hatch if a client ever reports a session a person IS
#      driving as unattended).
#   2. CLAUDE_CODE_SESSION_ATTENDED=0 — set by Claude Code itself for headless
#      runs. Measured on 2.1.347: interactive = 1, `claude -p` = 0, and hook
#      processes see the same value as the Bash tool.
#   3. CLAUDE_CODE_ENTRYPOINT=sdk-cli, only when (2) is absent — `claude -p` on a
#      Claude Code too old to set SESSION_ATTENDED. Other sdk-* entrypoints are
#      deliberately NOT treated as unattended: an SDK host can have a person in
#      front of it, and a false "unattended" silently drops that person's time.
#
# Pure bash (no date/sed/grep), so it behaves the same on GNU and BSD userland.

# tracker_unattended_reason — prints the signal that marked this run unattended
# and returns 0; prints nothing and returns 1 for an attended (normal) session.
tracker_unattended_reason() {
  case "${COYOTE_TRACKER_UNATTENDED:-}" in
    1|true|yes|TRUE|YES)
      printf 'COYOTE_TRACKER_UNATTENDED=%s' "$COYOTE_TRACKER_UNATTENDED"
      return 0 ;;
    0|false|no|FALSE|NO)
      return 1 ;;
  esac
  if [ "${CLAUDE_CODE_SESSION_ATTENDED:-}" = "0" ]; then
    printf 'CLAUDE_CODE_SESSION_ATTENDED=0'
    return 0
  fi
  if [ -z "${CLAUDE_CODE_SESSION_ATTENDED:-}" ] && [ "${CLAUDE_CODE_ENTRYPOINT:-}" = "sdk-cli" ]; then
    printf 'CLAUDE_CODE_ENTRYPOINT=sdk-cli'
    return 0
  fi
  return 1
}
