#!/usr/bin/env bash
# Tests for skills/handoff/scripts/spawn-pane.sh
# Uses --dry-run so no iTerm2 is touched; TERM_PROGRAM is set per case to
# exercise the guard. Portable (no BSD-date dependency) — runs on Linux CI too.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HELPER="$REPO_ROOT/skills/handoff/scripts/spawn-pane.sh"

# Scrub the runner's own iTerm2 session id so cases that don't set it inline see an
# empty value (not whatever tab this test happens to run in). Inline
# `ITERM_SESSION_ID=… run …` still overrides per case.
unset ITERM_SESSION_ID

pass=0; fail=0

# Run HELPER; capture out/err/rc. First arg is the TERM_PROGRAM to simulate.
run() {
  local term="$1"; shift
  local tmp_out tmp_err
  tmp_out="$(mktemp)"; tmp_err="$(mktemp)"
  set +e
  env TERM_PROGRAM="$term" ITERM_SESSION_ID="${ITERM_SESSION_ID:-}" PATH="$PATH" HOME="$HOME" bash "$HELPER" "$@" \
    >"$tmp_out" 2>"$tmp_err"
  RC=$?
  set -e
  STDOUT="$(cat "$tmp_out")"; STDERR="$(cat "$tmp_err")"
  rm -f "$tmp_out" "$tmp_err"
}
assert() {
  local desc="$1" cond="$2"
  if eval "$cond"; then echo "PASS: $desc"; pass=$((pass+1))
  else echo "FAIL: $desc"; echo "  STDOUT: $STDOUT"; echo "  STDERR: $STDERR"; echo "  RC: $RC"; fail=$((fail+1)); fi
}
field() { echo "$STDOUT" | sed -n "s/^$1=//p"; }

# --- dry-run happy path ---
run "iTerm.app" --dry-run run-tests /tmp
assert "dry-run exits 0"                    '[[ $RC -eq 0 ]]'
assert "NAME is slug + suffix"              '[[ "$(field NAME)" =~ ^run-tests-[0-9a-f]{4}$ ]]'
assert "CWD echoes the passed dir"          '[[ "$(field CWD)" == "/tmp" ]]'
assert "LAUNCH_CMD cds to cwd"              '[[ "$(field LAUNCH_CMD)" == cd\ /tmp\ * ]]'
assert "LAUNCH_CMD names the session"       '[[ "$(field LAUNCH_CMD)" == *"claude --name run-tests-"* ]]'
# The accept setting is load-bearing: without it the relayed brief would be held.
assert "LAUNCH_CMD sets crossSessionInbound accept" \
  $'[[ "$(field LAUNCH_CMD)" == *"--settings \'{\\"crossSessionInbound\\":\\"accept\\"}\'"* ]]'
assert "dry-run reports LAUNCHED=dry-run"   '[[ "$(field LAUNCHED)" == "dry-run" ]]'
assert "no --permission-mode by default"    '[[ "$(field LAUNCH_CMD)" != *"--permission-mode"* ]]'
CLAUDE_CONFIG_DIR=/some/config run "iTerm.app" --dry-run fresh /tmp
assert "a fresh spawn never carries CLAUDE_CONFIG_DIR" '[[ $RC -eq 0 && "$(field LAUNCH_CMD)" != *CLAUDE_CONFIG_DIR* ]]'

# --- invoker session id: split targets handoff's own pane, not the focused one ---
ITERM_SESSION_ID="w0t2p1:ABC-123-DEF" run "iTerm.app" --dry-run tabbed /tmp
assert "INVOKER_SESSION strips the wNtNpN prefix" '[[ "$(field INVOKER_SESSION)" == "ABC-123-DEF" ]]'

ITERM_SESSION_ID="BARE-UUID-NO-COLON" run "iTerm.app" --dry-run tabbed /tmp
assert "INVOKER_SESSION passes a colon-less id through" '[[ "$(field INVOKER_SESSION)" == "BARE-UUID-NO-COLON" ]]'

ITERM_SESSION_ID="" run "iTerm.app" --dry-run tabbed /tmp
assert "empty ITERM_SESSION_ID -> empty INVOKER_SESSION (AppleScript falls back)" '[[ -z "$(field INVOKER_SESSION)" ]]'

# Unset (not just empty): older iTerm2 doesn't export it, and the script runs
# under `set -u`. run() always passes the variable, so call env -u directly.
set +e
STDOUT="$(env -u ITERM_SESSION_ID TERM_PROGRAM=iTerm.app "$HELPER" --dry-run unset-id /tmp 2>/dev/null)"; RC=$?
set -e
assert "unset ITERM_SESSION_ID is tolerated (exit 0, empty INVOKER_SESSION)" '[[ $RC -eq 0 && -z "$(field INVOKER_SESSION)" ]]'

# --- default cwd is $PWD ---
run "iTerm.app" --dry-run just-a-slug
assert "cwd defaults to invocation dir"     '[[ -n "$(field CWD)" && -d "$(field CWD)" ]]'

# --- --perm-mode passthrough & validation ---
run "iTerm.app" --dry-run --perm-mode acceptEdits edits /tmp
assert "--perm-mode appends --permission-mode" '[[ "$(field LAUNCH_CMD)" == *"--permission-mode acceptEdits"* ]]'

run "iTerm.app" --dry-run --perm-mode=plan edits /tmp
assert "--perm-mode=X form also appends" '[[ "$(field LAUNCH_CMD)" == *"--permission-mode plan"* ]]'

run "iTerm.app" --dry-run --perm-mode
assert "--perm-mode with no value exits 4" '[[ $RC -eq 4 ]]'

run "iTerm.app" --dry-run --perm-mode 'acceptEdits; rm -rf ~' edits /tmp
assert "shell-metachar perm-mode rejected (exit 4)" '[[ $RC -eq 4 ]]'
assert "rejected perm-mode never reaches LAUNCH_CMD"  '[[ "$STDOUT" != *"rm -rf"* ]]'

# --- HANDOFF_SETTLE_DELAY validation (it's coerced to a number in AppleScript) ---
# The env var propagates through run()'s `env` (no -i), same as ITERM_SESSION_ID.
HANDOFF_SETTLE_DELAY="0.5" run "iTerm.app" --dry-run settle /tmp
assert "decimal settle delay accepted (exit 0)"  '[[ $RC -eq 0 ]]'

HANDOFF_SETTLE_DELAY="abc" run "iTerm.app" --dry-run settle /tmp
assert "non-numeric settle delay exits 4"        '[[ $RC -eq 4 ]]'
assert "non-numeric settle delay names the var"  '[[ "$STDERR" == *"HANDOFF_SETTLE_DELAY"* ]]'

# A dot-only value slips past the char class but fails AppleScript's `as number`,
# so it must be rejected here (needs at least one digit).
HANDOFF_SETTLE_DELAY="." run "iTerm.app" --dry-run settle /tmp
assert "dot-only settle delay exits 4"           '[[ $RC -eq 4 ]]'

HANDOFF_SETTLE_DELAY="1; rm -rf ~" run "iTerm.app" --dry-run settle /tmp
assert "shell-metachar settle delay rejected (exit 4)" '[[ $RC -eq 4 ]]'

# --- iTerm2 guard ---
run "Apple_Terminal" --dry-run run-tests /tmp
assert "non-iTerm exits 2"                  '[[ $RC -eq 2 ]]'
assert "non-iTerm explains the requirement" '[[ "$STDERR" == *"iTerm2"* ]]'

run "" --dry-run run-tests /tmp
assert "unset TERM_PROGRAM exits 2"         '[[ $RC -eq 2 ]]'

# --- argument validation ---
run "iTerm.app" --dry-run
assert "missing slug exits 4"               '[[ $RC -eq 4 ]]'

run "iTerm.app" --dry-run "bad slug"
assert "unsafe slug exits 4"                '[[ $RC -eq 4 ]]'

run "iTerm.app" --dry-run 'evil;rm'
assert "shell-metachar slug exits 4"        '[[ $RC -eq 4 ]]'

run "iTerm.app" --dry-run good-slug /no/such/dir
assert "nonexistent cwd exits 4"            '[[ $RC -eq 4 ]]'

run "iTerm.app" --dry-run --bogus good-slug /tmp
assert "unknown option exits 4"             '[[ $RC -eq 4 ]]'

run "iTerm.app" --dry-run one two three
assert "too many arguments exits 4"         '[[ $RC -eq 4 ]]'

# --- cwd with spaces survives quoting ---
sp="$(mktemp -d "${TMPDIR:-/tmp}/handoff test XXXXXX")"; trap 'rm -rf "$sp"' EXIT
run "iTerm.app" --dry-run spaced "$sp"
assert "spaced cwd exits 0"                 '[[ $RC -eq 0 ]]'
assert "spaced cwd is escaped in LAUNCH_CMD" '[[ "$(field LAUNCH_CMD)" == *"handoff\\ test"* ]]'

# --- real (non-dry-run) path with fake osascript/ps: SESSION_ID (gh #319) ---
# The fake osascript records the launch line (item 1 of argv) and returns a fixed
# new-pane id for the split; the fake ps lists that launch line as a running
# process, so the success poll finds it. With FAKE_PS_EMPTY set, ps lists nothing
# and the launch times out.
fk="$(mktemp -d)"; trap 'rm -rf "$sp" "$fk"' EXIT
mkdir -p "$fk/bin"
cat > "$fk/bin/osascript" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
case "${2:-}" in
  *"claude --"*) printf '%s\n' "$2" > "$FK/launch"; echo "NEW-PANE-ID-42" ;;
  *) echo "last pane line" ;;
esac
EOF
cat > "$fk/bin/ps" <<'EOF'
#!/usr/bin/env bash
[ -n "${FAKE_PS_EMPTY:-}" ] || cat "$FK/launch" 2>/dev/null
EOF
cat > "$fk/bin/sleep" <<'EOF'
#!/usr/bin/env bash
:
EOF
chmod +x "$fk/bin/osascript" "$fk/bin/ps" "$fk/bin/sleep"

FK="$fk" PATH="$fk/bin:$PATH" run "iTerm.app" live /tmp
assert "real launch exits 0"                      '[[ $RC -eq 0 ]]'
assert "real launch prints the new pane SESSION_ID" '[[ "$(field SESSION_ID)" == "NEW-PANE-ID-42" ]]'
assert "real launch reports LAUNCHED=yes"         '[[ "$(field LAUNCHED)" == "yes" ]]'

FK="$fk" FAKE_PS_EMPTY=1 HANDOFF_REGISTER_TIMEOUT=1 PATH="$fk/bin:$PATH" run "iTerm.app" live /tmp
assert "timed-out launch exits 5"                 '[[ $RC -eq 5 ]]'
assert "timed-out launch still prints SESSION_ID (so the pane can be closed)" \
  '[[ "$(field SESSION_ID)" == "NEW-PANE-ID-42" ]]'

run "iTerm.app" --dry-run nopane /tmp
assert "dry-run prints no SESSION_ID (no pane exists)" '[[ "$STDOUT" != *"SESSION_ID="* ]]'

# --- --resume: reopen a closed pane by Claude session id or name (gh #372) ---
# Fixture transcripts live under a temp CLAUDE_CONFIG_DIR, in the project dir
# Claude Code derives from the cwd: every non-alphanumeric char becomes '-'.
# The dir is encoded from the physical path; passing the logical path (on macOS
# $TMPDIR sits under /var -> /private/var) exercises the realpath candidate.
cfg="$(mktemp -d)"; rcwd="$(mktemp -d)"; trap 'rm -rf "$sp" "$fk" "$cfg" "$rcwd"' EXIT
proj="$cfg/projects/$(cd "$rcwd" && pwd -P | sed 's/[^a-zA-Z0-9]/-/g')"
mkdir -p "$proj"
U1="11111111-1111-4111-8111-111111111111"   # yahoo-pane-5c79
U2="22222222-2222-4222-8222-222222222222"   # renamed: old-name-0001 -> new-name-0002
U3="33333333-3333-4333-8333-333333333333"   # coordinator: only mentions yahoo-pane-5c79
U4="44444444-4444-4444-8444-444444444444"   # dup-name-aaaa
U5="55555555-5555-4555-8555-555555555555"   # dup-name-aaaa
U6="66666666-6666-4666-8666-666666666666"   # no name record at all
U7="77777777-7777-4777-8777-777777777777"   # unsafe name
title() { printf '{"type":"custom-title","customTitle":"%s","sessionId":"%s"}\n{"type":"agent-name","agentName":"%s","sessionId":"%s"}\n' "$2" "$1" "$2" "$1"; }
{ echo '{"type":"user","message":"start"}'; title "$U1" yahoo-pane-5c79; } > "$proj/$U1.jsonl"
{ title "$U2" old-name-0001; echo '{"type":"user","message":"x"}'; title "$U2" new-name-0002; } > "$proj/$U2.jsonl"
{ title "$U3" coord-0003; echo '{"type":"user","message":"re-open yahoo-pane-5c79 \"customTitle\":\"yahoo-pane-5c79\""}'; } > "$proj/$U3.jsonl"
title "$U4" dup-name-aaaa > "$proj/$U4.jsonl"
title "$U5" dup-name-aaaa > "$proj/$U5.jsonl"
echo '{"type":"user","message":"unnamed"}' > "$proj/$U6.jsonl"
title "$U7" 'evil;rm-x' > "$proj/$U7.jsonl"
# A pane that entered a worktree is filed under the worktree's own project dir
# (<cwd>/.claude/worktrees/<x> encodes as <proj>--claude-worktrees-<x>), and
# `claude --resume <id>` from the main checkout still finds it there.
U8="88888888-8888-4888-8888-888888888888"   # wt-pane-0008, filed under a worktree
mkdir -p "$proj--claude-worktrees-feat"; title "$U8" wt-pane-0008 > "$proj--claude-worktrees-feat/$U8.jsonl"
# A sibling repo whose path merely extends this one's is not searched.
U9="99999999-9999-4999-8999-999999999990"
mkdir -p "$proj-sibling"; title "$U9" sib-pane-0009 > "$proj-sibling/$U9.jsonl"
# The same session found under both the main and a worktree project dir is one match.
U10="aaaaaaaa-0000-4000-8000-00000000000a"
mkdir -p "$proj--claude-worktrees-other"
title "$U10" twice-pane-000a > "$proj/$U10.jsonl"; cp "$proj/$U10.jsonl" "$proj--claude-worktrees-other/"
# A non-session file carrying a session's title (a copied backup, or a name with
# shell metachars) must not count: its basename would land on the launch line.
cp "$proj/$U1.jsonl" "$proj/yahoo copy.jsonl"; cp "$proj/$U1.jsonl" "$proj/x;echo hi.jsonl"
U11="bbbbbbbb-0000-4000-8000-00000000000b"   # named like the script itself
title "$U11" spawn-pane.sh-abcd > "$proj/$U11.jsonl"
U12="cccccccc-0000-4000-8000-00000000000c"
title "$U12" spawn-pane.sh > "$proj/$U12.jsonl"
# A subagent transcript under a session dir must not count as a session.
mkdir -p "$proj/$U1/subagents"; title "$U1" yahoo-pane-5c79 > "$proj/$U1/subagents/agent-x.jsonl"

SETTINGS_RE=$'--settings \'{"crossSessionInbound":"accept"}\''
rrun() { CLAUDE_CONFIG_DIR="$cfg" run "iTerm.app" "$@"; }

rrun --dry-run --resume yahoo-pane-5c79 "$rcwd"
assert "resume by name exits 0"                     '[[ $RC -eq 0 ]]'
assert "resume by name keeps the original NAME"     '[[ "$(field NAME)" == "yahoo-pane-5c79" ]]'
assert "resume by name prints the resolved CLAUDE_SESSION" '[[ "$(field CLAUDE_SESSION)" == "$U1" ]]'
assert "resume LAUNCH_CMD resumes the id under the old name with accept settings" \
  '[[ "$(field LAUNCH_CMD)" == *"claude --resume $U1 --name yahoo-pane-5c79 $SETTINGS_RE"* ]]'
# The pane's fresh shell doesn't inherit the caller's env: carry the config dir over.
assert "resume LAUNCH_CMD carries the CLAUDE_CONFIG_DIR it resolved in" \
  '[[ "$(field LAUNCH_CMD)" == *"&& CLAUDE_CONFIG_DIR=$(printf %q "$cfg") claude --resume "* ]]'
# A relative CLAUDE_CONFIG_DIR is resolved against the caller's dir, not the
# pane's cwd it cds into first.
pushd "$(dirname "$cfg")" >/dev/null
CLAUDE_CONFIG_DIR="$(basename "$cfg")" run "iTerm.app" --dry-run --resume yahoo-pane-5c79 "$rcwd"
popd >/dev/null
assert "a relative CLAUDE_CONFIG_DIR resolves and reaches the pane as an absolute path" \
  '[[ $RC -eq 0 && "$(field LAUNCH_CMD)" == *"&& CLAUDE_CONFIG_DIR=$(printf %q "$(cd "$cfg" && pwd)") claude --resume $U1 "* ]]'
assert "resume dry-run reports LAUNCHED=dry-run"    '[[ "$(field LAUNCHED)" == "dry-run" ]]'

rrun --dry-run --resume="$U1" "$rcwd"
assert "resume by id (=form) exits 0"               '[[ $RC -eq 0 ]]'
assert "resume by id reads the name from the transcript" '[[ "$(field NAME)" == "yahoo-pane-5c79" ]]'

rrun --dry-run --resume new-name-0002 "$rcwd"
assert "renamed session resolves by its latest name" '[[ $RC -eq 0 && "$(field CLAUDE_SESSION)" == "$U2" ]]'
rrun --dry-run --resume old-name-0001 "$rcwd"
assert "a superseded name no longer resolves (exit 6)" '[[ $RC -eq 6 ]]'
rrun --dry-run --resume "$U2" "$rcwd"
assert "resume by id uses the latest name"           '[[ "$(field NAME)" == "new-name-0002" ]]'

rrun --dry-run --resume wt-pane-0008 "$rcwd"
assert "a worktree-filed session resolves by name from the main checkout" \
  '[[ $RC -eq 0 && "$(field CLAUDE_SESSION)" == "$U8" && "$(field CWD)" == "$rcwd" ]]'
rrun --dry-run --resume "$U8" "$rcwd"
assert "a worktree-filed session resolves by id"      '[[ $RC -eq 0 && "$(field NAME)" == "wt-pane-0008" ]]'
rrun --dry-run --resume twice-pane-000a "$rcwd"
assert "one session id under two project dirs is not ambiguous" '[[ $RC -eq 0 && "$(field CLAUDE_SESSION)" == "$U10" ]]'
rrun --dry-run --resume sib-pane-0009 "$rcwd"
assert "a sibling repo's project dir is not searched (exit 6)" '[[ $RC -eq 6 ]]'

rrun --dry-run --resume no-such-pane "$rcwd"
assert "missing name exits 6"                        '[[ $RC -eq 6 ]]'
assert "missing name says nothing matched"           '[[ "$STDERR" == *"no-such-pane"* && "$STDOUT" != *"LAUNCH_CMD="* ]]'

rrun --dry-run --resume dup-name-aaaa "$rcwd"
assert "ambiguous name exits 6"                      '[[ $RC -eq 6 ]]'
assert "ambiguous name lists every matching id"      '[[ "$STDERR" == *"$U4"* && "$STDERR" == *"$U5"* ]]'

rrun --dry-run --resume 99999999-9999-4999-8999-999999999999 "$rcwd"
assert "unknown session id exits 6"                  '[[ $RC -eq 6 ]]'
rrun --dry-run --resume "$U6" "$rcwd"
assert "session id with no name exits 6"             '[[ $RC -eq 6 ]]'
rrun --dry-run --resume "$U7" "$rcwd"
assert "unsafe transcript name is refused (exit 6)"  '[[ $RC -eq 6 && "$STDOUT" != *"evil;rm"* ]]'
rrun --dry-run --resume 'evil;rm' "$rcwd"
assert "unsafe --resume target is refused (exit 4)"  '[[ $RC -eq 4 ]]'

rrun --dry-run --resume yahoo-pane-5c79 /tmp
assert "a cwd with no such session exits 6"          '[[ $RC -eq 6 ]]'
rrun --dry-run --resume
assert "--resume with no value exits 4"              '[[ $RC -eq 4 ]]'
rrun --dry-run --resume "" "$rcwd"
assert "--resume with an empty value exits 4, not slug mode" '[[ $RC -eq 4 && "$STDERR" == *"--resume requires"* ]]'
rrun --dry-run --resume= "$rcwd"
assert "--resume= with an empty value exits 4"       '[[ $RC -eq 4 ]]'
rrun --dry-run --resume yahoo-pane-5c79 some-slug "$rcwd"
assert "resume takes no slug (too many args exits 4)" '[[ $RC -eq 4 ]]'

rrun --dry-run --perm-mode acceptEdits --resume yahoo-pane-5c79 "$rcwd"
assert "resume passes --perm-mode through"           '[[ "$(field LAUNCH_CMD)" == *"--permission-mode acceptEdits"* ]]'

# Live-name refusal: the fake ps lists FAKE_PS_LINES as "pid ppid command".
# KID is its parent (the subshell the script forked for $(ps …), or the script
# itself if bash exec'd ps directly) and PARENT is KID's parent, read from the
# real ps. It runs before the dry-run exit, so dry-run reaches it too.
cat > "$fk/bin/ps" <<'EOF'
#!/usr/bin/env bash
if [ -n "${FAKE_PS_LINES:-}" ]; then
  parent="$(/bin/ps -o ppid= -p "$PPID" | tr -d ' ')"
  lines="${FAKE_PS_LINES//KID/$PPID}"; printf '%s\n' "${lines//PARENT/$parent}"
elif [ -z "${FAKE_PS_EMPTY:-}" ]; then cat "$FK/launch" 2>/dev/null; fi
EOF
chmod +x "$fk/bin/ps"
rm -f "$fk/launch"
prun() { FK="$fk" CLAUDE_CONFIG_DIR="$cfg" PATH="$fk/bin:$PATH" run "iTerm.app" "$@"; }

FAKE_PS_LINES="9001 1 node /x/cli.js --name yahoo-pane-5c79 --settings {}" prun --dry-run --resume yahoo-pane-5c79 "$rcwd"
assert "a live --name holder is refused (exit 7)"    '[[ $RC -eq 7 && "$STDERR" == *"yahoo-pane-5c79"* ]]'
FAKE_PS_LINES="9001 1 claude --resume $U1" prun --dry-run --resume yahoo-pane-5c79 "$rcwd"
assert "a live --resume of the same id is refused (exit 7)" '[[ $RC -eq 7 ]]'
FAKE_PS_LINES="9001 1 claude --name yahoo-pane-5c79-extra --settings {}" prun --dry-run --resume yahoo-pane-5c79 "$rcwd"
assert "a longer name sharing the prefix is not a collision" '[[ $RC -eq 0 ]]'
# This script and the shell that called it carry the target on their command
# lines; as the script's own process and its ancestor, neither is a holder.
FAKE_PS_LINES="KID PARENT bash ./skills/handoff/scripts/spawn-pane.sh --dry-run --resume $U1 $rcwd
PARENT 5001 bash ./skills/handoff/scripts/spawn-pane.sh --dry-run --resume $U1 $rcwd
5001 1 /bin/zsh -c ./skills/handoff/scripts/spawn-pane.sh --resume $U1 --name yahoo-pane-5c79 " \
  prun --dry-run --resume "$U1" "$rcwd"
assert "the script and its calling shell are not holders" '[[ $RC -eq 0 ]]'
# A forked copy of the calling shell (e.g. the shell's side of a pipe) shares its
# command line but isn't an ancestor; it isn't a holder either.
FAKE_PS_LINES="KID PARENT bash ./skills/handoff/scripts/spawn-pane.sh --dry-run --resume $U1 $rcwd
PARENT 5001 bash ./skills/handoff/scripts/spawn-pane.sh --dry-run --resume $U1 $rcwd
5001 1 /bin/zsh -c ./skills/handoff/scripts/spawn-pane.sh --resume $U1 --name yahoo-pane-5c79 | cat
5002 5001 /bin/zsh -c ./skills/handoff/scripts/spawn-pane.sh --resume $U1 --name yahoo-pane-5c79 | cat" \
  prun --dry-run --resume "$U1" "$rcwd"
assert "a forked copy of the calling shell is not a holder" '[[ $RC -eq 0 ]]'
# ...but an unrelated process with the same command line is.
FAKE_PS_LINES="7001 1 /bin/zsh -c claude --resume $U1 --name yahoo-pane-5c79 " prun --dry-run --resume "$U1" "$rcwd"
assert "a non-ancestor carrying the target is a holder (exit 7)" '[[ $RC -eq 7 ]]'
# Names read from transcripts can look like the script itself.
FAKE_PS_LINES="9001 1 claude --name spawn-pane.sh-abcd --settings {}" prun --dry-run --resume spawn-pane.sh-abcd "$rcwd"
assert "a holder whose name starts with spawn-pane.sh is still refused (exit 7)" '[[ $RC -eq 7 ]]'
FAKE_PS_LINES="9001 1 claude --name spawn-pane.sh --settings {}" prun --dry-run --resume spawn-pane.sh "$rcwd"
assert "a holder named exactly spawn-pane.sh is still refused (exit 7)" '[[ $RC -eq 7 ]]'

FAKE_PS_EMPTY="" prun --resume yahoo-pane-5c79 "$rcwd"
assert "real resume exits 0"                         '[[ $RC -eq 0 ]]'
assert "real resume prints the pane SESSION_ID and CLAUDE_SESSION" \
  '[[ "$(field SESSION_ID)" == "NEW-PANE-ID-42" && "$(field CLAUDE_SESSION)" == "$U1" ]]'
assert "real resume reports LAUNCHED=yes"            '[[ "$(field LAUNCHED)" == "yes" ]]'

echo "----"
echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
