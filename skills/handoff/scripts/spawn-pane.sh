#!/usr/bin/env bash
# spawn-pane.sh — open a new iTerm2 split pane and launch a fresh `claude`
# session in it, ready to receive a relayed brief over cross-session messaging.
# macOS + iTerm2 only (uses osascript against iTerm's AppleScript API).
#
# The new session launches with `--settings '{"crossSessionInbound":"accept"}'`
# so the caller's relayed brief is DELIVERED, not held for approval — without it
# the whole point of the skill breaks (a bypass-vs-prompt class mismatch would
# leave the brief sitting in a hold dialog in the new pane). See the skill's
# SKILL.md and the cross-session-messaging docs.
#
# Usage:
#   spawn-pane.sh [--dry-run] [--perm-mode <mode>] <slug> [cwd]
#   spawn-pane.sh [--dry-run] [--perm-mode <mode>] --resume <session-id|name> [cwd]
#
#   <slug>        Short kebab-case label for the work (e.g. "run-tests"). A random
#                 suffix is appended to form the session --name, so concurrent
#                 handoffs are very unlikely to collide and get auto-renamed by
#                 Claude Code (a rename would break the caller's known address).
#   [cwd]         Working directory for the new session (default: $PWD — the
#                 same directory the caller is in).
#   --perm-mode   Passed through as `claude --permission-mode <mode>` (e.g.
#                 acceptEdits). Omitted by default: interactive, so the visible
#                 pane prompts for permissions like any hands-on session.
#   --resume      Reopen a closed pane's Claude session instead of starting a
#                 fresh one (gh #372): `claude --resume <id> --name <its name>`,
#                 so it keeps its context and peers' address for it still works.
#                 Takes a Claude session UUID or the pane's name, looked up in
#                 the transcripts of [cwd]'s project dir under CLAUDE_CONFIG_DIR
#                 (else ~/.claude). No slug in this form. Prints CLAUDE_SESSION=.
#   --dry-run     Print what would be launched (NAME=, CWD=, LAUNCH_CMD=) and
#                 exit without touching iTerm2 or polling. Used by tests and to
#                 preview the launch line.
#
# Prints KEY=VALUE lines on success. A real (non-dry-run) launch also prints
# SESSION_ID= (the new pane's iTerm2 session id, for close-pane.sh) once the
# split exists, then polls until the new claude process is up (so the caller
# needs at most a couple of ListAgents checks, never a poll loop) and prints
# LAUNCHED=yes, or LAUNCHED=timeout
# with a non-zero exit if the process never appeared.
#
# Exit: 0 ok, 2 not iTerm2, 3 pane not created, 4 usage error, 5 launch timeout,
# 6 --resume target not found, ambiguous or unusable, 7 --resume target is live.
set -u

REGISTER_TIMEOUT="${HANDOFF_REGISTER_TIMEOUT:-20}"  # seconds to wait for the process
SETTLE_DELAY="${HANDOFF_SETTLE_DELAY:-1}"           # seconds to let the new pane's shell settle before typing
SETTINGS_JSON='{"crossSessionInbound":"accept"}'

USAGE='usage: spawn-pane.sh [--dry-run] [--perm-mode <mode>] <slug> [cwd] | [--dry-run] [--perm-mode <mode>] --resume <session-id|name> [cwd]'
dry_run="no"
perm_mode=""
resume=""
slug=""
cwd=""
pos1="" pos2="" extra="no"

# Anything typed onto the pane's launch line (slug, resume target, a name read
# from a transcript) is held to this charset, so it needs no shell quoting.
is_safe_token() { case "$1" in ''|*[!a-zA-Z0-9._-]*) return 1 ;; esac; }
UUID_RE='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)   dry_run="yes"; shift ;;
    --perm-mode) [ $# -ge 2 ] || { echo "ERROR: --perm-mode requires a value." >&2; exit 4; }
                 perm_mode="$2"; shift 2 ;;
    --perm-mode=*) perm_mode="${1#*=}"; shift ;;
    --resume)    [ $# -ge 2 ] && [ -n "$2" ] || { echo "ERROR: --resume requires a session id or name." >&2; exit 4; }
                 resume="$2"; shift 2 ;;
    --resume=*)  resume="${1#*=}"; [ -n "$resume" ] || { echo "ERROR: --resume requires a session id or name." >&2; exit 4; }
                 shift ;;
    -*)          echo "ERROR: unknown option '$1' ($USAGE)." >&2; exit 4 ;;
    *)           if [ -z "$pos1" ]; then pos1="$1"; elif [ -z "$pos2" ]; then pos2="$1"; else extra="yes"; fi
                 shift ;;
  esac
done

# A resume has no slug, so its one positional is the cwd.
if [ -n "$resume" ]; then
  [ -z "$pos2" ] && [ "$extra" = "no" ] || { echo "ERROR: too many arguments (--resume takes no slug; $USAGE)." >&2; exit 4; }
  cwd="$pos1"
  # The target is grepped for and may be typed onto the launch line: same charset as a slug.
  is_safe_token "$resume" || { echo "ERROR: --resume '$resume' has unsafe characters — use a session UUID or pane name." >&2; exit 4; }
else
  [ "$extra" = "no" ] || { echo "ERROR: too many arguments." >&2; exit 4; }
  slug="$pos1"; cwd="$pos2"
  [ -n "$slug" ] || { echo "ERROR: a <slug> is required ($USAGE)." >&2; exit 4; }
fi
# Slug must be safe to drop straight onto a shell command line as `--name <slug>`.
[ -n "$resume" ] || is_safe_token "$slug" || { echo "ERROR: slug '$slug' has unsafe characters — use letters, digits, dot, underscore, dash." >&2; exit 4; }
[ -n "$cwd" ] || cwd="$PWD"
[ -d "$cwd" ] || { echo "ERROR: cwd '$cwd' is not a directory." >&2; exit 4 ;}
# perm_mode also lands on the launch line typed into the pane, so it needs the same
# shell-safety guard as slug. Permission-mode names are letters only (default,
# acceptEdits, plan, bypassPermissions, …); rejecting anything else keeps a stray
# value from smuggling shell metacharacters onto that line.
if [ -n "$perm_mode" ]; then
  case "$perm_mode" in
    *[!a-zA-Z]*) echo "ERROR: --perm-mode '$perm_mode' is not a valid permission mode (letters only, e.g. acceptEdits)." >&2; exit 4 ;;
  esac
fi

# SETTLE_DELAY is coerced to a number inside the AppleScript (`as number`); a
# non-numeric value throws there and misreports as a generic pane-creation error.
# Validate it here for a clear message instead. Allow a decimal (e.g. 0.5) but a
# single dot and digits only, and require at least one digit — so a dot-only value
# (`.`, which slips past the char class but also fails `as number`), an empty value,
# multiple dots, and shell metacharacters are all rejected up front.
case "$SETTLE_DELAY" in
  *[0-9]*) : ;;  # has a digit — fall through to the character/dot checks below
  *) echo "ERROR: HANDOFF_SETTLE_DELAY='$SETTLE_DELAY' is not a number (seconds, e.g. 1 or 0.5)." >&2; exit 4 ;;
esac
case "$SETTLE_DELAY" in
  *[!0-9.]*|*.*.*) echo "ERROR: HANDOFF_SETTLE_DELAY='$SETTLE_DELAY' is not a number (seconds, e.g. 1 or 0.5)." >&2; exit 4 ;;
esac

# Guard: this only works from iTerm2. Read $TERM_PROGRAM (Claude Code exports the
# host terminal into it) rather than probing the app, so the failure is a clear
# message instead of an AppleScript error. Tests set TERM_PROGRAM to exercise both.
if [ "${TERM_PROGRAM:-}" != "iTerm.app" ]; then
  echo "ERROR: handoff needs iTerm2 (TERM_PROGRAM='${TERM_PROGRAM:-unset}', expected 'iTerm.app'). This skill is macOS + iTerm2 only." >&2
  exit 2
fi

# Name = slug + a random hex suffix so concurrent handoffs are very unlikely to
# share a name (a collision would trigger Claude Code's auto-rename, which breaks
# the address the caller holds). The caller reads NAME= back and addresses the new
# session by it. Probabilistic, not guaranteed — but 16 bits is ample here.
#
# A resume instead reuses the session's own name, read from its transcript.
# Claude Code stores a session at <config>/projects/<cwd with every
# non-alphanumeric char turned into '-'>/<uuid>.jsonl, and writes its name as
# top-level {"type":"custom-title",...} / {"type":"agent-name",...} records, the
# last one current (a /rename appends). Only those record lines count: another
# session's transcript that merely mentions the name in its text is not a match.
# Resolved once, against the caller's dir: the pane cds to [cwd] before it starts
# claude, so a relative CLAUDE_CONFIG_DIR would name a different place there.
config_dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
case "$config_dir" in /*) ;; *) config_dir="$PWD/$config_dir" ;; esac
session_name() {
  grep -E '^\{"type":"(custom-title|agent-name)"' "$1" 2>/dev/null | tail -1 |
    sed -nE 's/.*"(customTitle|agentName)":"([^"]*)".*/\2/p'
}
resolve_resume() {
  local dirs=() d p f base hits="" n=0
  # Both the path as given and its realpath (macOS /tmp is /private/tmp): which
  # one Claude Code encoded depends on how the original pane was started. Plus
  # the worktrees under it: a session that entered <cwd>/.claude/worktrees/<x>
  # has its whole transcript moved to that worktree's project dir, and
  # `claude --resume <id>` run from <cwd> still finds it there, even once the
  # worktree is removed (verified against Claude Code, gh #372).
  for p in "$(CDPATH='' cd "$cwd" && pwd)" "$(CDPATH='' cd "$cwd" && pwd -P)"; do
    base="$config_dir/projects/$(printf '%s' "$p" | sed 's/[^a-zA-Z0-9]/-/g')"
    for d in "$base" "$base--claude-worktrees-"*; do
      [ -d "$d" ] || continue
      case " ${dirs[*]-} " in *" $d "*) continue ;; esac
      dirs+=("$d")
    done
  done
  [ "${#dirs[@]}" -gt 0 ] || { echo "ERROR: no Claude sessions recorded for cwd '$cwd' under $config_dir/projects. Pass the closed pane's original cwd." >&2; exit 6; }

  if [[ "$resume" =~ $UUID_RE ]]; then
    for d in "${dirs[@]}"; do [ -f "$d/$resume.jsonl" ] && hits="$d/$resume.jsonl" && break; done
    [ -n "$hits" ] || { echo "ERROR: no session '$resume' for cwd '$cwd' (looked in: ${dirs[*]})." >&2; exit 6; }
    claude_session="$resume"
    name="$(session_name "$hits")"
    [ -n "$name" ] || { echo "ERROR: session '$resume' has no name to resume under." >&2; exit 6; }
  else
    # Prefilter with a fixed-string grep (transcripts are large), then confirm the
    # file's CURRENT name is exactly the target. Top-level files only: subagent
    # transcripts live in <uuid>/subagents/.
    for d in "${dirs[@]}"; do
      while IFS= read -r f; do
        [ -n "$f" ] && [ "$(session_name "$f")" = "$resume" ] || continue
        f="$(basename "$f" .jsonl)"
        # The id comes from the filename and lands on the launch line: only a
        # session file (<uuid>.jsonl) counts, not e.g. a copied backup.
        [[ "$f" =~ $UUID_RE ]] || continue
        # One session found under two project dirs is still one session.
        case " $hits " in *" $f "*) continue ;; esac
        hits="${hits:+$hits }$f"; n=$((n + 1))
      done <<<"$(grep -lF "\"$resume\"" "$d"/*.jsonl 2>/dev/null)"
    done
    [ "$n" -gt 0 ] || { echo "ERROR: no session named '$resume' for cwd '$cwd' (looked in: ${dirs[*]})." >&2; exit 6; }
    [ "$n" -eq 1 ] || { echo "ERROR: $n sessions are named '$resume' — resume one by id: $hits" >&2; exit 6; }
    claude_session="$hits"
    name="$resume"
  fi
  # The name came from a file and is typed onto the launch line: hold it to the slug charset.
  is_safe_token "$name" || { echo "ERROR: session '$claude_session' is named '$name', which has unsafe characters for the launch line." >&2; exit 6; }
}

# Refuse to resume a session that is still running: a second holder of the name
# would be auto-renamed by Claude Code, and two processes on one transcript
# would interleave. Matches `--name <name>` / `--resume <id>` (or -n / -r) as
# whole words. This script and every process above it (the caller's shell, its
# Claude session) carry the target on their command lines too, so they are
# skipped by pid, not by a text match: a holder's name can look like this
# script's. So are forked copies of them, which share an ancestor's exact command
# line: the subshell this script forks for $(ps …), or the caller shell's side
# of a pipe. A session renamed or resumed by hand can slip past this, so SKILL.md
# also has the caller check ListAgents first.
refuse_if_live() {
  local procs pid ppid cmd skip own_cmds p line depth=0
  procs="$(ps -Awwo pid=,ppid=,command= 2>/dev/null)"
  skip=" " own_cmds=$'\n' p=$$
  while [ "$depth" -lt 64 ]; do
    line="$(printf '%s\n' "$procs" | awk -v p="$p" '$1 == p { print; exit }')"
    [ -n "$line" ] || break
    read -r pid ppid cmd <<<"$line"
    skip="$skip$pid " own_cmds="$own_cmds$cmd"$'\n'
    case "$ppid" in 0|1) break ;; esac
    p="$ppid"; depth=$((depth + 1))
  done
  while read -r pid ppid cmd; do
    case "$skip" in *" $pid "*) continue ;; esac
    case "$own_cmds" in *$'\n'"$cmd"$'\n'*) continue ;; esac
    case " $cmd " in
      *" --name $name "*|*" -n $name "*|*" --resume $claude_session "*|*" -r $claude_session "*)
        echo "ERROR: a live session already holds '$name' ($claude_session): $cmd" >&2
        echo "  Message it by name instead, or close it first." >&2
        exit 7 ;;
    esac
  done <<<"$procs"
}

claude_session=""
if [ -n "$resume" ]; then
  resolve_resume
  refuse_if_live
else
  suffix="$(printf '%04x' "$RANDOM")"
  name="${slug}-${suffix}"
fi

# The pane must be split off the session that INVOKED handoff — not whatever
# session happens to be focused when osascript runs (that lands the pane in the
# wrong tab if the user has since switched away). iTerm2 exports the invoking
# session's UUID as $ITERM_SESSION_ID ("w0t0p0:<UUID>"); the part after the colon
# matches an AppleScript session's `id`. Empty (older iTerm2) falls back to the
# current session in the AppleScript below.
invoker_id="${ITERM_SESSION_ID:-}"   # unset under older iTerm2; `set -u` would abort
invoker_id="${invoker_id##*:}"

# Build the launch command as ONE shell line to type into the new pane. cwd is
# %q-quoted so spaces survive; SETTINGS_JSON stays single-quoted so the pane's
# shell hands it to claude intact. This whole string is passed to AppleScript as
# an argv element (never interpolated into the AppleScript source), so `write text`
# sends it verbatim — the three quoting layers (bash -> AppleScript -> shell)
# never collide.
q_cwd="$(printf '%q' "$cwd")"
# --name stays directly before --settings in both forms: the wait below matches that pair.
# A new pane starts a fresh login shell, so it doesn't inherit this env: a resume
# carries CLAUDE_CONFIG_DIR over, so claude reads the config dir the transcript
# was found in.
resume_arg="" env_prefix=""
if [ -n "$claude_session" ]; then
  resume_arg="--resume ${claude_session} "
  [ -n "${CLAUDE_CONFIG_DIR:-}" ] && env_prefix="CLAUDE_CONFIG_DIR=$(printf '%q' "$config_dir") "
fi
launch_cmd="cd ${q_cwd} && ${env_prefix}claude ${resume_arg}--name ${name} --settings '${SETTINGS_JSON}'"
[ -n "$perm_mode" ] && launch_cmd="${launch_cmd} --permission-mode ${perm_mode}"

echo "NAME=${name}"
[ -n "$claude_session" ] && echo "CLAUDE_SESSION=${claude_session}"
echo "CWD=${cwd}"
echo "INVOKER_SESSION=${invoker_id}"
echo "LAUNCH_CMD=${launch_cmd}"

if [ "$dry_run" = "yes" ]; then
  echo "LAUNCHED=dry-run"
  exit 0
fi

# Split the INVOKING iTerm2 session vertically (the cmd+d equivalent) and type the
# launch line into the new pane. The AppleScript is a QUOTED heredoc, so nothing
# from bash is interpolated into it; the command, the invoker's session id, and the
# settle delay all arrive via `on run argv`. It finds the session whose id matches
# (so the pane lands in handoff's own tab, not the focused one); an empty id falls
# back to the current session. On success it returns the NEW pane's id so a launch
# timeout below can read that pane back for diagnostics.
# Each AppleScript is read into a variable by a top-level QUOTED heredoc and fed
# to osascript on stdin with <<<. A heredoc inside $(...) breaks stock macOS
# bash 3.2 (an apostrophe in its body is parsed as an open quote), and
# `#!/usr/bin/env bash` runs 3.2 on a Mac without Homebrew bash.
IFS= read -r -d '' SPLIT_SCRIPT <<'APPLESCRIPT' || true
on run argv
  set theCmd to item 1 of argv
  set wantId to item 2 of argv
  set settleDelay to (item 3 of argv) as number
  tell application "iTerm"
    if (count of windows) is 0 then error "no iTerm2 window is open" number 2
    if wantId is "" then
      set target to current session of current window
    else
      set target to missing value
      repeat with w in windows
        repeat with t in tabs of w
          repeat with s in sessions of t
            if (id of s) is wantId then set target to s
          end repeat
        end repeat
      end repeat
      if target is missing value then error "handoff's own iTerm2 session (" & wantId & ") was not found" number 4
    end if
    tell target
      set newSession to (split vertically with same profile)
    end tell
    tell newSession
      -- Let the new shell finish printing its login banner and draw its first
      -- prompt so the split/focus transition's stray input settles. This is the
      -- secondary guard — the Ctrl-U below is the real defense.
      delay settleDelay
      -- Clear anything already sitting in the pane's input buffer BEFORE typing.
      -- The tty input queue is FIFO: a stray char injected at split time (which
      -- prepended `cd`->`dcd` in issue #274) is already queued ahead of us, so this
      -- Ctrl-U — readline's line-discard, sent with no trailing newline so it isn't
      -- executed — is consumed as stray-then-discard, leaving a clean line for the
      -- command even if the shell hasn't drawn its prompt yet.
      write text (character id 21) newline no
      write text theCmd
    end tell
    return (id of newSession)
  end tell
end run
APPLESCRIPT
if ! new_session_id="$(osascript - "$launch_cmd" "$invoker_id" "$SETTLE_DELAY" <<<"$SPLIT_SCRIPT")"; then
  echo "ERROR: could not create the iTerm2 pane (is a window open, and has iTerm2 been granted Automation access? see README)." >&2
  echo "LAUNCHED=failed"
  exit 3
fi

# The new pane's own iTerm2 session id — what close-pane.sh takes. Printed here,
# after the split and before the wait, so it reaches the caller on the timeout
# path too: a half-started pane still has to be closable. Closing by id is the
# only reliable handle; matching pane contents by name fails once the name
# scrolls out of the buffer (gh #319).
echo "SESSION_ID=${new_session_id}"

# Wait for the worker process to come up so the caller can message it right away.
# Match the unique `--name <name> --settings` signature — not a leading `claude`
# token, since some install shapes exec the CLI as e.g. `node .../cli.js`. The [-]
# bracket trick makes the pattern (a literal `--name …`) not match this grep's own
# entry in the ps listing. By now osascript has exited, so nothing else carries it.
waited=0
while [ "$waited" -lt "$REGISTER_TIMEOUT" ]; do
  if ps -Awwo command= | grep -q "[-]-name ${name} --settings"; then
    echo "LAUNCHED=yes"
    exit 0
  fi
  sleep 1
  waited=$(( waited + 1 ))
done

echo "WARNING: the new session's claude process didn't appear within ${REGISTER_TIMEOUT}s — the pane may still be starting. Check the pane, then confirm with ListAgents before messaging." >&2

# Diagnosability (issue #274): a mangled launch line fails as this same timeout,
# so read the new pane's visible text back and show its last few lines. If the
# command was corrupted (e.g. `zsh: command not found: dcd`), that's the tell —
# without this the timeout is opaque. Best-effort: any readback failure is silent.
if [ -n "$new_session_id" ]; then
  IFS= read -r -d '' READBACK_SCRIPT <<'APPLESCRIPT' || true
on run argv
  set wantId to item 1 of argv
  tell application "iTerm"
    repeat with w in windows
      repeat with t in tabs of w
        repeat with s in sessions of t
          if (id of s) is wantId then return (contents of s)
        end repeat
      end repeat
    end repeat
  end tell
  return ""
end run
APPLESCRIPT
  pane_tail="$(osascript - "$new_session_id" <<<"$READBACK_SCRIPT" 2>/dev/null)"
  # Trim to the last few non-blank lines so the hint is compact.
  pane_tail="$(printf '%s\n' "$pane_tail" | grep -v '^[[:space:]]*$' | tail -5)"
  if [ -n "$pane_tail" ]; then
    echo "  Last lines in the new pane (check for a corrupted command line):" >&2
    printf '%s\n' "$pane_tail" | sed 's/^/    | /' >&2
  fi
fi

echo "LAUNCHED=timeout"
exit 5
