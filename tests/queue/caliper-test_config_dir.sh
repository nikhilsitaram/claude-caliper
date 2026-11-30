#!/usr/bin/env bash
# Regression test for #352: the queue state dir must follow CLAUDE_CONFIG_DIR.
#
# The statusline wrapper and every reader (check-usage, compute-fire,
# guard-marker, stopfailure-resume) resolve the same directory:
#   QUEUE_STATE_FILE (pin) > QUEUE_STATE_DIR > $CLAUDE_CONFIG_DIR/queue > $HOME/.claude/queue
# Before the fix the readers ignored CLAUDE_CONFIG_DIR, read ~/.claude/queue (a
# different config dir's file) and exited 2, so /coordinate ran ungated.
#
# Every run sets HOME to a temp dir and sets or unsets CLAUDE_CONFIG_DIR
# explicitly, so the real ~/.claude* dirs are never touched.
# macOS/BSD only (consumers use `date -r`); skips on GNU date.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WRAPPER="$REPO_ROOT/skills/queue/scripts/statusline-wrapper.sh"
COMPUTE_FIRE="$REPO_ROOT/skills/queue/scripts/compute-fire.sh"
CHECK_USAGE="$REPO_ROOT/skills/usage-guard/scripts/check-usage.sh"
MARKER_SH="$REPO_ROOT/skills/usage-guard/scripts/guard-marker.sh"
STOPFAIL_SH="$REPO_ROOT/skills/usage-guard/scripts/stopfailure-resume.sh"

if ! date -r 0 >/dev/null 2>&1; then
  echo "SKIP: config-dir test requires BSD date (-r epoch); not available here."
  exit 0
fi

pass=0; fail=0
ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT
FAKE_HOME="$ROOT/home"
CFG="$ROOT/cfg dir"            # a space in the path: the dir is now config-derived
DEFAULT_Q="$FAKE_HOME/.claude/queue"
CFG_Q="$CFG/queue"
now="$(date +%s)"
F5=$(( (now/3600 + 2)*3600 + 17*60 ))

assert() {
  local desc="$1" cond="$2"
  if eval "$cond"; then echo "PASS: $desc"; pass=$((pass+1))
  else echo "FAIL: $desc"; echo "  cond: $cond"; fail=$((fail+1)); fi
}
# run <cfg|-|''> <helper> [args...]: '-' unsets CLAUDE_CONFIG_DIR, '' sets it empty.
# QUEUE_STATE_DIR/QUEUE_STATE_FILE are always unset unless EXTRA_ENV adds one.
run() {
  local cfg="$1" helper="$2"; shift 2
  local cfg_env=(CLAUDE_CONFIG_DIR="$cfg")
  [ "$cfg" = "-" ] && cfg_env=(-u CLAUDE_CONFIG_DIR)
  local tmp_out tmp_err; tmp_out="$(mktemp)"; tmp_err="$(mktemp)"
  set +e
  printf '%s' "${STDIN:-}" | env -u QUEUE_STATE_FILE -u QUEUE_STATE_DIR "${cfg_env[@]}" \
    CLAUDE_CODE_SESSION_ID=sess-x ${EXTRA_ENV:+"$EXTRA_ENV"} QUEUE_STATUSLINE=cat \
    HOME="$FAKE_HOME" PATH="$PATH" "$helper" "$@" >"$tmp_out" 2>"$tmp_err"
  RC=$?
  set -e
  STDOUT="$(cat "$tmp_out")"; STDERR="$(cat "$tmp_err")"
  rm -f "$tmp_out" "$tmp_err"
}
field() { echo "$STDOUT" | sed -n "s/^$1=//p"; }
legacy() {  # legacy <dir> <used>: write a legacy shared state.json
  mkdir -p "$1"
  printf '{"resets_at":%s,"used_percentage":%s,"captured_at":%s}\n' "$F5" "$2" "$now" > "$1/state.json"
}
reset_dirs() { rm -rf "$FAKE_HOME" "$CFG"; mkdir -p "$FAKE_HOME"; }

# --- The #352 repro: config-dir state is numeric, the default dir holds a null 5h ---
reset_dirs
legacy "$CFG_Q" 91
legacy "$DEFAULT_Q" null
run "$CFG" "$CHECK_USAGE" 90
assert "CLAUDE_CONFIG_DIR set -> reads \$CLAUDE_CONFIG_DIR/queue (91, exit 10)" '[[ $RC -eq 10 && "$(field USED_PCT)" == "91.0" ]]'
assert "STATE_FILE names the config-dir file"                                 '[[ "$(field STATE_FILE)" == "$CFG_Q/state.json" ]]'

# --- Unset / empty CLAUDE_CONFIG_DIR -> $HOME/.claude/queue ---
reset_dirs
legacy "$DEFAULT_Q" 12
run - "$CHECK_USAGE"
assert "CLAUDE_CONFIG_DIR unset -> reads \$HOME/.claude/queue (12)"  '[[ $RC -eq 0 && "$(field USED_PCT)" == "12.0" ]]'
run "" "$CHECK_USAGE"
assert "CLAUDE_CONFIG_DIR empty -> treated as unset (12)"            '[[ $RC -eq 0 && "$(field USED_PCT)" == "12.0" ]]'

# --- QUEUE_STATE_DIR still wins over CLAUDE_CONFIG_DIR ---
reset_dirs
legacy "$CFG_Q" 50
legacy "$ROOT/explicit" 7
EXTRA_ENV="QUEUE_STATE_DIR=$ROOT/explicit" run "$CFG" "$CHECK_USAGE"
assert "QUEUE_STATE_DIR beats CLAUDE_CONFIG_DIR (7)" '[[ $RC -eq 0 && "$(field USED_PCT)" == "7.0" ]]'
rm -rf "$ROOT/explicit"

# --- compute-fire resolves the same dir ---
reset_dirs
legacy "$CFG_Q" 40
run "$CFG" "$COMPUTE_FIRE"
assert "compute-fire reads \$CLAUDE_CONFIG_DIR/queue (exit 0, fires after F5)" "[[ \$RC -eq 0 && \"\$(field FIRE_EPOCH)\" -ge $F5 ]]"

# --- The wrapper (producer) writes under the config dir; the reader finds it ---
reset_dirs
STDIN="{\"session_id\":\"sess-x\",\"rate_limits\":{\"five_hour\":{\"resets_at\":$F5,\"used_percentage\":33}}}" \
  run "$CFG" "$WRAPPER"
assert "wrapper writes \$CLAUDE_CONFIG_DIR/queue/state.d/<sid>.json" '[[ -f "$CFG_Q/state.d/sess-x.json" ]]'
assert "wrapper writes nothing under \$HOME/.claude"                  '[[ ! -e "$FAKE_HOME/.claude" ]]'
run "$CFG" "$CHECK_USAGE"
assert "reader picks up the producer's own file (33, SOURCE=own)"    '[[ "$(field USED_PCT)" == "33.0" && "$(field SOURCE)" == "own" ]]'
# Fallback scan over a path with a space (no own file for this session id).
EXTRA_ENV="CLAUDE_CODE_SESSION_ID=sess-other" run "$CFG" "$CHECK_USAGE"
assert "fallback scan works when the dir path has a space (33)"      '[[ $RC -eq 0 && "$(field USED_PCT)" == "33.0" && "$(field SOURCE)" == "fallback" ]]'

# --- guard-marker + stopfailure-resume follow the config dir ---
reset_dirs
STDIN="TASK: x" run "$CFG" "$MARKER_SH" set
assert "guard-marker writes \$CLAUDE_CONFIG_DIR/queue/active-guard.json" '[[ $RC -eq 0 && -f "$CFG_Q/active-guard.json" ]]'
STDIN='{}' run "$CFG" "$STOPFAIL_SH"
assert "stopfailure writes \$CLAUDE_CONFIG_DIR/queue/pending-resume.json" '[[ -f "$CFG_Q/pending-resume.json" ]]'
assert "neither touches \$HOME/.claude"                                   '[[ ! -e "$FAKE_HOME/.claude" ]]'

# --- Diagnostics: STATE_FILE on error lines; a mismatch hint on exit 1 ---
reset_dirs
legacy "$CFG_Q" null
run "$CFG" "$CHECK_USAGE"
assert "null window -> exit 2"                    '[[ $RC -eq 2 ]]'
assert "exit-2 stderr names the state file read"  '[[ "$STDERR" == *"STATE_FILE=$CFG_Q/state.json"* ]]'
reset_dirs
legacy "$DEFAULT_Q" 20
run "$CFG" "$CHECK_USAGE"
assert "no state in the config dir -> exit 1 (never reads the default dir)" '[[ $RC -eq 1 ]]'
assert "exit-1 hint names the resolved dir"       '[[ "$STDERR" == *"$CFG_Q"* ]]'
assert "exit-1 hint names the other dir with state" '[[ "$STDERR" == *"$DEFAULT_Q"* ]]'
reset_dirs
run "$CFG" "$CHECK_USAGE"
assert "no state anywhere -> exit 1 without the mismatch hint" '[[ $RC -eq 1 && "$STDERR" != *"$DEFAULT_Q"* ]]'
# The hint also fires when the default dir holds only per-session files.
reset_dirs
mkdir -p "$DEFAULT_Q/state.d"; printf '{}' > "$DEFAULT_Q/state.d/sess-y.json"
run "$CFG" "$CHECK_USAGE"
assert "hint fires on a state.d-only default dir" '[[ $RC -eq 1 && "$STDERR" == *"Hint: $DEFAULT_Q"* ]]'
# compute-fire shares the diagnostics (state_die in resolve-state.sh).
run "$CFG" "$COMPUTE_FIRE"
assert "compute-fire exit 1 names the searched dir and the hint" '[[ $RC -eq 1 && "$STDERR" == *"STATE_FILE=none (searched $CFG_Q)"* && "$STDERR" == *"Hint: $DEFAULT_Q"* ]]'
reset_dirs
mkdir -p "$CFG_Q"; printf '{"resets_at":null,"used_percentage":null,"captured_at":%s}\n' "$now" > "$CFG_Q/state.json"
run "$CFG" "$COMPUTE_FIRE"
assert "compute-fire exit 2 names the state file read" '[[ $RC -eq 2 && "$STDERR" == *"STATE_FILE=$CFG_Q/state.json"* ]]'

# --- Precedence matrix over the inlined copies (wrapper, stopfailure hook) and
# guard-marker: each must land in the dir queue_state_dir would pick. ---
# case: <label> <cfg arg> <EXTRA_ENV> <expected dir>
matrix_case() {
  local label="$1" cfg="$2" extra="$3" want="$4"
  reset_dirs; rm -rf "$ROOT/explicit"
  STDIN="{\"session_id\":\"sess-x\",\"rate_limits\":{\"five_hour\":{\"resets_at\":$F5,\"used_percentage\":5}}}" \
    EXTRA_ENV="$extra" run "$cfg" "$WRAPPER"
  assert "[$label] wrapper writes under $want" '[[ -f "$want/state.d/sess-x.json" ]]'
  STDIN="T" EXTRA_ENV="$extra" run "$cfg" "$MARKER_SH" set
  assert "[$label] guard-marker writes under $want" '[[ -f "$want/active-guard.json" ]]'
  STDIN='{}' EXTRA_ENV="$extra" run "$cfg" "$STOPFAIL_SH"
  assert "[$label] stopfailure hook writes under $want" '[[ -f "$want/pending-resume.json" ]]'
  # The skill finds the breadcrumb via `guard-marker.sh pending` (shared
  # resolver); it must name exactly where the hook's inlined copy wrote.
  EXTRA_ENV="$extra" run "$cfg" "$MARKER_SH" pending
  assert "[$label] guard-marker pending names the hook's breadcrumb" '[[ "$STDOUT" == "$want/pending-resume.json" && -f "$STDOUT" ]]'
}
matrix_case "config dir unset" - "" "$DEFAULT_Q"
matrix_case "config dir empty" "" "" "$DEFAULT_Q"
matrix_case "QUEUE_STATE_DIR beats config dir" "$CFG" "QUEUE_STATE_DIR=$ROOT/explicit" "$ROOT/explicit"


# --- guard-marker set warns about a hook copy that predates config-dir support ---
reset_dirs
mkdir -p "$DEFAULT_Q"
printf '#!/usr/bin/env bash\nSTATE_DIR="${QUEUE_STATE_DIR:-$HOME/.claude/queue}"\n' > "$DEFAULT_Q/stopfailure-resume.sh"
STDIN="T" run "$CFG" "$MARKER_SH" set
assert "stale hook copy + config dir -> set warns (still exit 0)" '[[ $RC -eq 0 && "$STDERR" == *"WARNING: $DEFAULT_Q/stopfailure-resume.sh"* ]]'
STDIN="T" run - "$MARKER_SH" set
assert "stale hook copy but default dir in use -> no warning"   '[[ $RC -eq 0 && -z "$STDERR" ]]'
cp "$STOPFAIL_SH" "$DEFAULT_Q/stopfailure-resume.sh"
STDIN="T" run "$CFG" "$MARKER_SH" set
assert "current hook copy -> no warning"                         '[[ $RC -eq 0 && -z "$STDERR" ]]'

echo "----"
echo "config-dir: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
