#!/usr/bin/env bash
# resolve-state.sh — shared state-dir/state-file selector, sourced by
# check-usage.sh, compute-fire.sh and guard-marker.sh (which uses only
# queue_state_dir). NOT executable on its own.
#
# Usage-window state is keyed per session: statusline-wrapper.sh writes
# <state dir>/state.d/<session_id>.json (see queue_state_dir), so a session
# signed into a DIFFERENT account/plan (whose payload may lack the five_hour window, or carry
# a different weekly percentage under the same Monday reset epoch) writes its
# OWN file and can never poison ours. This function picks which file a consumer
# should read.
#
# resolve_state_file <window:5h|7d> [need:used|resets]
#   Returns 0 and sets RESOLVED_STATE_FILE (the path to read) +
#   RESOLVED_SOURCE=pinned|own|fallback|legacy (so the caller can surface WHICH
#   file it read — see the fallback caveat below). Returns 1 when no candidate
#   exists at all (caller maps that to its "no state file" exit).
#
#   `need` is the field the consumer actually reads, so the freshest-numeric
#   FALLBACK scan (step 2) requires THAT field to be numeric — `used`
#   (used_percentage; check-usage) or `resets` (resets_at; compute-fire). Without
#   it a file with a numeric percentage but a null reset time could be picked and
#   then rejected by compute-fire. Default `used`.
#
#   Results come back in globals, NOT stdout: the caller must invoke this
#   directly (`resolve_state_file 5h`), never in a `$(...)` — a command
#   substitution runs in a subshell, so RESOLVED_SOURCE would be lost.
#
# Selection order:
#   0. QUEUE_STATE_FILE non-empty -> that exact file (legacy single-file pin:
#      tests, and users who relocated state before per-session keying).
#   1. Our own session's file ($CLAUDE_CODE_SESSION_ID) -> authoritative. Read it
#      even if the requested window is null: a null there means "our window is
#      genuinely unavailable" (caller -> exit 2), which must NEVER silently fall
#      through to another session's number.
#   2. No own file -> the freshest state.d file (newest mtime) that carries a
#      NUMERIC reading for the requested window. mtime == captured_at here (the
#      wrapper stamps at write time), so `ls -t` and captured_at agree.
#   3. Legacy shared <state dir>/state.json, if present.
#
# LOAD-BEARING ASSUMPTION: step 1 only fires when the statusline payload's
# `.session_id` (what the wrapper keys the write on) equals this process's
# $CLAUDE_CODE_SESSION_ID (what we key the read on). Claude Code populates both
# from the same session UUID (the transcript file is named by it), so they match
# for a consumer running in the SAME session that renders the statusline — which
# is where queue/usage-guard invoke these scripts. They do NOT match for a
# consumer run inside a dispatched subagent (its own CLAUDE_CODE_SESSION_ID), so
# such a caller falls to step 2. That fallback picks the freshest numeric file,
# which on a multi-account machine may be ANOTHER account's session — the very
# thing per-session keying prevents for step 1. RESOLVED_SOURCE!=own is the
# signal that this weaker guarantee is in play; callers surface it.
#
# Config (env): QUEUE_STATE_DIR (default $CLAUDE_CONFIG_DIR/queue, else
# ~/.claude/queue); QUEUE_STATE_FILE (unset by default; set non-empty to pin a
# single legacy file).

# queue_state_dir — print the queue state directory. Precedence:
#   QUEUE_STATE_FILE (its dirname) > QUEUE_STATE_DIR > $CLAUDE_CONFIG_DIR/queue
#   > $HOME/.claude/queue
# Empty values count as unset. CLAUDE_CONFIG_DIR matters because the statusline
# wrapper runs under the same config dir as the session: falling back to
# ~/.claude/queue there reads ANOTHER config dir's state (#352).
# statusline-wrapper.sh and stopfailure-resume.sh inline the same default — users
# copy those two out of the plugin, so they can't source this file.
queue_state_dir() {
  if [ -n "${QUEUE_STATE_FILE:-}" ]; then dirname "$QUEUE_STATE_FILE"
  else printf '%s\n' "${QUEUE_STATE_DIR:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/queue}"; fi
}

resolve_state_file() {
  local window="$1" need="${2:-used}"
  RESOLVED_STATE_FILE=""
  RESOLVED_SOURCE=""

  # 0. Explicit single-file pin (empty is treated as unset).
  if [ -n "${QUEUE_STATE_FILE:+set}" ]; then
    RESOLVED_SOURCE="pinned"
    RESOLVED_STATE_FILE="$QUEUE_STATE_FILE"
    return 0
  fi

  local dir; dir="$(queue_state_dir)"
  local sd="$dir/state.d"

  # 1. Own session's file is authoritative.
  local sid="${CLAUDE_CODE_SESSION_ID:-}"
  if [ -n "$sid" ] && [ -f "$sd/$sid.json" ]; then
    RESOLVED_SOURCE="own"
    RESOLVED_STATE_FILE="$sd/$sid.json"
    return 0
  fi

  # 2. Freshest state.d file with a numeric value for the field this consumer needs.
  local base upath
  if [ "$need" = "resets" ]; then base="resets_at"; else base="used_percentage"; fi
  if [ "$window" = "7d" ]; then upath=".seven_day.$base"; else upath=".$base"; fi
  if [ -d "$sd" ]; then
    # Read ls line by line: the dir derives from CLAUDE_CONFIG_DIR/HOME, so it
    # may contain spaces that a `for f in $(ls ...)` would split on.
    local f
    while IFS= read -r f; do
      if jq -e "($upath) | type == \"number\"" "$f" >/dev/null 2>&1; then
        RESOLVED_SOURCE="fallback"
        RESOLVED_STATE_FILE="$f"
        return 0
      fi
    done < <(ls -t "$sd"/*.json 2>/dev/null)
  fi

  # 3. Legacy shared file.
  if [ -f "$dir/state.json" ]; then
    RESOLVED_SOURCE="legacy"
    RESOLVED_STATE_FILE="$dir/state.json"
    return 0
  fi

  return 1
}

# state_die <rc> <msg> — the consumers' shared error exit. Prints the ERROR, then
# STATE_FILE= naming the file read (or the dir searched), so a read from the
# wrong config dir is visible at a glance (#352). When no file was found and the
# default ~/.claude/queue holds state while this run reads elsewhere, adds a hint.
# Call after resolve_state_file; exits the calling script.
state_die() {
  local rc="$1" msg="$2" dir other
  dir="$(queue_state_dir)"
  echo "ERROR: $msg" >&2
  if [ -n "${RESOLVED_STATE_FILE:-}" ] && [ -f "$RESOLVED_STATE_FILE" ]; then
    echo "STATE_FILE=$RESOLVED_STATE_FILE" >&2
  else
    other="$HOME/.claude/queue"
    if [ "$other" != "$dir" ] && { [ -f "$other/state.json" ] || ls "$other"/state.d/*.json >/dev/null 2>&1; }; then
      echo "Hint: $other has usage state but this run reads $dir. That may be another config dir's sessions, or this config dir's statusLine writing there (a wrapper copied before CLAUDE_CONFIG_DIR support, or QUEUE_STATE_FILE/QUEUE_STATE_DIR set on the statusLine command alone) — check this config dir's statusLine command." >&2
    fi
    echo "STATE_FILE=none (searched $dir)" >&2
  fi
  exit "$rc"
}
