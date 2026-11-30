#!/usr/bin/env bash
# guard-marker.sh set|clear|pending   — manage the "active --queue run" marker.
#
# The marker (active-guard.json, beside the queue state file) is the single gate
# the StopFailure backstop keys on: a rate-limit hook does work ONLY while this
# marker is present, and no-ops otherwise. A `/usage-guard --queue` run writes it
# once at start (original task + environment) and clears it the moment the run
# stops, the task completes, or it queues its own continuation at the threshold
# — i.e. once there is nothing left for the backstop to rescue.
#
#   set      reads the CONTINUATION PAYLOAD on stdin; writes {updated_at, cwd,
#            payload} atomically.
#   clear    removes the marker (idempotent — fine if already gone).
#   pending  prints the path of the breadcrumb the StopFailure hook writes
#            (pending-resume.json), so callers never re-derive the state dir.
#
# Config (env): the marker lives beside the usage state, in the directory
# resolve-state.sh's queue_state_dir picks (QUEUE_STATE_FILE's dirname >
# QUEUE_STATE_DIR > $CLAUDE_CONFIG_DIR/queue > ~/.claude/queue).
set -u

# shellcheck source=../../queue/scripts/resolve-state.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/../../queue/scripts" && pwd)/resolve-state.sh"
STATE_DIR="$(queue_state_dir)"
MARKER="$STATE_DIR/active-guard.json"

# A hook copied (to the README's ~/.claude/queue path) from a version without
# CLAUDE_CONFIG_DIR support keeps looking for the marker in ~/.claude/queue, so
# under any other state dir it silently no-ops. Warn when that copy is present.
warn_stale_hook() {
  local old="$HOME/.claude/queue/stopfailure-resume.sh"
  if [ "$STATE_DIR" != "$HOME/.claude/queue" ] && [ -f "$old" ] && ! grep -q CLAUDE_CONFIG_DIR "$old" 2>/dev/null; then
    echo "WARNING: $old predates CLAUDE_CONFIG_DIR support and looks for this marker in ~/.claude/queue, not $STATE_DIR — copy stopfailure-resume.sh from the plugin again or the rate-limit backstop won't fire." >&2
  fi
}

case "${1:-}" in
  set)
    mkdir -p "$STATE_DIR"
    payload="$(cat)"
    tmp="$MARKER.tmp.$$"
    # jq builds the JSON so the payload is escaped correctly regardless of content.
    if jq -n --argjson now "$(date +%s)" --arg cwd "$PWD" --arg p "$payload" \
        '{updated_at:$now, cwd:$cwd, payload:$p}' > "$tmp" 2>/dev/null; then
      mv "$tmp" "$MARKER"
    else
      rm -f "$tmp"
      echo "ERROR: failed to write marker $MARKER." >&2
      exit 1
    fi
    warn_stale_hook
    ;;
  clear)
    rm -f "$MARKER"
    ;;
  pending)
    printf '%s\n' "$STATE_DIR/pending-resume.json"
    ;;
  *)
    echo "usage: guard-marker.sh set|clear|pending   (set reads payload on stdin)" >&2
    exit 64
    ;;
esac
