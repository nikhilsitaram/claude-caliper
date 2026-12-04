#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$REPO_ROOT/bin/caliper-commit-memory"
SEED="$REPO_ROOT/bin/seed-agent-memory"
SYNC="$REPO_ROOT/bin/sync-agent-memory"
CLEAR="$REPO_ROOT/bin/clear-worktree-scratch"

pass=0
fail=0
TMPDIR_BASE="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_BASE"' EXIT

# Isolate from the host's git config (excludesfile, signing, hooks).
export GIT_CONFIG_GLOBAL="$TMPDIR_BASE/gitconfig" GIT_CONFIG_NOSYSTEM=1 XDG_CONFIG_HOME="$TMPDIR_BASE/xdg"
git config --global user.email "test@example.com"
git config --global user.name "test"
git config --global commit.gpgsign false
git config --global init.defaultBranch main

check() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then
    echo "PASS: $desc"; pass=$((pass + 1))
  else
    echo "FAIL: $desc"; fail=$((fail + 1))
  fi
}

check_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    echo "PASS: $desc"; pass=$((pass + 1))
  else
    echo "FAIL: $desc (expected=[$expected] actual=[$actual])"; fail=$((fail + 1))
  fi
}

run_in() {
  local dir="$1"; shift
  (cd "$dir" && "$@")
}

MEM=".claude/agent-memory/agent-x"

# $fix: a main checkout on main with phase-a checked out in a nested phase
# worktree, as orchestrate lays them out. "tracked" commits agent memory
# (with "union", MEMORY.md gets merge=union); "untracked" keeps it only in
# the main checkout, uncommitted and not ignored.
new_fixture() {
  local fix="$TMPDIR_BASE/$1" mode="$2"
  mkdir -p "$fix"
  fix="$(cd "$fix" && pwd -P)"
  git -C "$fix" init -q
  echo "app" > "$fix/app.txt"
  mkdir -p "$fix/$MEM"
  printf '# Index\n- [old](old.md)\n' > "$fix/$MEM/MEMORY.md"
  echo "old" > "$fix/$MEM/old.md"
  [[ "${3:-}" == union ]] && echo '.claude/agent-memory/**/MEMORY.md merge=union' > "$fix/.gitattributes"
  if [[ "$mode" == tracked ]]; then
    git -C "$fix" add -A
  else
    git -C "$fix" add app.txt
  fi
  git -C "$fix" commit -qm init
  git -C "$fix" worktree add -q "$fix/.claude/worktrees/phase-a" -b phase-a
  "$SEED" "$fix/.claude/worktrees/phase-a"
  echo "$fix"
}

# task <fix> <id> <note>: dispatch a task worktree off the phase worktree,
# then have its implementer commit code and write + index a note afterwards.
task() {
  local phase="$1/.claude/worktrees/phase-a" id="$2" note="$3"
  git -C "$phase" worktree add -q "$phase/.claude/worktrees/$id" -b "$id"
  "$SEED" "$phase/.claude/worktrees/$id"
  local wt="$phase/.claude/worktrees/$id"
  echo "$id" > "$wt/$id.txt"
  git -C "$wt" add "$id.txt"
  git -C "$wt" commit -qm "$id: work"
  echo "$note" > "$wt/$MEM/$note.md"
  echo "- [$note]($note.md)" >> "$wt/$MEM/MEMORY.md"
}

# finish <fix> <id>: dispatch-subagents After Completion step 3 — commit
# memory, merge into the phase branch, clear, bare remove, delete the branch.
# Called in an && / || list, where set -e is off: every step returns on failure.
finish() {
  local phase="$1/.claude/worktrees/phase-a" id="$2"
  local wt="$phase/.claude/worktrees/$id"
  "$SCRIPT" "$wt" "chore($id): agent memory" "$phase" >/dev/null || return 1
  git -C "$phase" merge -q --no-edit "$id" >/dev/null || return 1
  "$CLEAR" "$wt" || return 1
  git -C "$phase" worktree remove "$wt" || return 1
  git -C "$phase" branch -q -d "$id"
}

# Test 1: tracked memory. The note and index line the implementer wrote after
# its last commit land on the task branch, so the bare remove succeeds and
# the phase branch carries them; main got them through the sync first.
fix="$(new_fixture t1 tracked)"
task "$fix" a1 alpha
phase="$fix/.claude/worktrees/phase-a"; wt="$phase/.claude/worktrees/a1"
out="$("$SCRIPT" "$wt" "chore(a1): agent memory" "$phase" 2>&1)" && rc=0 || rc=$?
check_eq "t1: exits 0" "0" "$rc"
check_eq "t1: task worktree clean" "" "$(git -C "$wt" status --porcelain)"
check_eq "t1: commit subject" "chore(a1): agent memory" "$(git -C "$wt" log -1 --format=%s)"
check_eq "t1: commit holds only memory" "$MEM/MEMORY.md $MEM/alpha.md" "$(git -C "$wt" show --name-only --format= HEAD | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
check "t1: reports the commit" grep -q "COMMITTED" <<<"$out"
check "t1: main got the note before the commit" test -f "$fix/$MEM/alpha.md"
check "t1: main's index got the pointer" grep -qxF -- "- [alpha](alpha.md)" "$fix/$MEM/MEMORY.md"
phase="$fix/.claude/worktrees/phase-a"
git -C "$phase" merge -q --no-edit a1 >/dev/null
check "t1: clear succeeds" "$CLEAR" "$wt"
check "t1: bare worktree remove succeeds" git -C "$phase" worktree remove "$wt"
check_eq "t1: phase branch carries the note" "alpha" "$(git -C "$phase" show HEAD:"$MEM/alpha.md")"

# Test 2: nothing dirty under tracked memory: no commit, exit 0.
fix="$(new_fixture t2 tracked)"
phase="$fix/.claude/worktrees/phase-a"
git -C "$phase" worktree add -q "$phase/.claude/worktrees/a1" -b a1
"$SEED" "$phase/.claude/worktrees/a1"
wt="$phase/.claude/worktrees/a1"
before="$(git -C "$wt" rev-parse HEAD)"
check "t2: exits 0" "$SCRIPT" "$wt" "chore(a1): agent memory" "$phase"
check_eq "t2: no commit made" "$before" "$(git -C "$wt" rev-parse HEAD)"

# Test 3: memory the repo doesn't track: no commit, and the existing clear +
# bare remove flow is unchanged (the note reaches main through the sync).
fix="$(new_fixture t3 untracked)"
task "$fix" a1 alpha
phase="$fix/.claude/worktrees/phase-a"
wt="$phase/.claude/worktrees/a1"
before="$(git -C "$wt" rev-parse HEAD)"
check "t3: exits 0" "$SCRIPT" "$wt" "chore(a1): agent memory" "$phase"
check_eq "t3: no commit made" "$before" "$(git -C "$wt" rev-parse HEAD)"
check_eq "t3: nothing staged" "" "$(git -C "$wt" diff --cached --name-only)"
finish "$fix" a1 && rc=0 || rc=$?
check_eq "t3: merge, clear and bare remove succeed" "0" "$rc"
check "t3: main got the note" test -f "$fix/$MEM/alpha.md"
check_eq "t3: phase branch carries no memory" "" "$(git -C "$phase" ls-files .claude/agent-memory)"

# Test 4: leftovers outside memory stay out of the commit, staged or not.
fix="$(new_fixture t4 tracked)"
task "$fix" a1 alpha
phase="$fix/.claude/worktrees/phase-a"; wt="$phase/.claude/worktrees/a1"
echo "staged" > "$wt/staged.txt"
git -C "$wt" add staged.txt
echo "edit" >> "$wt/app.txt"
check "t4: exits 0" "$SCRIPT" "$wt" "chore(a1): agent memory" "$phase"
check_eq "t4: commit holds only memory" "$MEM/MEMORY.md $MEM/alpha.md" "$(git -C "$wt" show --name-only --format= HEAD | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
check_eq "t4: staged leftover still staged" "staged.txt" "$(git -C "$wt" diff --cached --name-only)"
check_eq "t4: unstaged leftover still unstaged" "app.txt" "$(git -C "$wt" diff --name-only)"

# Test 5: two parallel tasks each index a note; with merge=union both merge
# into the phase branch cleanly, every task worktree is removed bare, and
# each pointer appears once.
fix="$(new_fixture t5 tracked union)"
task "$fix" a1 alpha
task "$fix" a2 beta
finish "$fix" a1 && rc=0 || rc=$?
check_eq "t5: first task finishes" "0" "$rc"
finish "$fix" a2 && rc=0 || rc=$?
check_eq "t5: second task finishes" "0" "$rc"
phase="$fix/.claude/worktrees/phase-a"
check_eq "t5: no unmerged paths" "" "$(git -C "$phase" ls-files -u)"
check_eq "t5: each pointer indexed once" "1 1" "$(grep -cxF -- '- [alpha](alpha.md)' "$phase/$MEM/MEMORY.md") $(grep -cxF -- '- [beta](beta.md)' "$phase/$MEM/MEMORY.md")"
check_eq "t5: phase worktree clean" "" "$(git -C "$phase" status --porcelain -- . ':(exclude).claude/worktrees')"

# Test 6: refusals. Wrong arity, the main checkout, a path inside a
# worktree but not its root (either argument), the worktree as its own
# target: non-zero, nothing committed.
fix="$(new_fixture t6 tracked)"
phase="$fix/.claude/worktrees/phase-a"
echo "dirty" >> "$fix/$MEM/old.md"
echo "dirty" >> "$phase/$MEM/old.md"
before="$(git -C "$fix" rev-parse HEAD)"
pbefore="$(git -C "$phase" rev-parse HEAD)"
rc_of() { "$@" >/dev/null 2>&1 && echo 0 || echo $?; }
check "t6: one argument is refused" test "$(rc_of "$SCRIPT" "$phase")" -ne 0
check "t6: an empty subject is refused" test "$(rc_of "$SCRIPT" "$phase" "")" -ne 0
check "t6: the main checkout is refused" test "$(rc_of "$SCRIPT" "$fix" "x" "$phase")" -ne 0
check_eq "t6: main checkout not committed" "$before" "$(git -C "$fix" rev-parse HEAD)"
check "t6: a non-root worktree is refused" test "$(rc_of "$SCRIPT" "$phase/.claude" "x")" -ne 0
check "t6: a non-root target is refused" test "$(rc_of "$SCRIPT" "$phase" "x" "$fix/.claude")" -ne 0
check "t6: the worktree as its own target is refused" test "$(rc_of "$SCRIPT" "$phase" "x" "$phase")" -ne 0
check_eq "t6: phase worktree not committed" "$pbefore" "$(git -C "$phase" rev-parse HEAD)"

# Test 7: a sync that can't take its lock commits nothing: main hasn't got
# the memory yet, and a later sync would skip it once committed.
fix="$(new_fixture t7 tracked)"
task "$fix" a1 alpha
phase="$fix/.claude/worktrees/phase-a"; wt="$phase/.claude/worktrees/a1"
mkdir -p "$fix/.claude/agent-memory/.sync.lock.d"
before="$(git -C "$wt" rev-parse HEAD)"
out="$(AGENT_MEMORY_LOCK_TRIES=1 "$SCRIPT" "$wt" "chore(a1): agent memory" "$phase" 2>&1)" && rc=0 || rc=$?
check "t7: exits non-zero" test "$rc" -ne 0
check_eq "t7: no commit made" "$before" "$(git -C "$wt" rev-parse HEAD)"
check_eq "t7: nothing staged" "" "$(git -C "$wt" diff --cached --name-only)"
rmdir "$fix/.claude/agent-memory/.sync.lock.d"

# Test 8: main held an untracked straggler note when the phase began, so seed
# copied it into both the phase and the task worktree. Committing it on the
# task branch would make the merge abort ("untracked working tree files would
# be overwritten"), so it stays uncommitted and the task finishes.
fix="$(new_fixture t8 tracked union)"
echo "straggler" > "$fix/$MEM/s.md"
phase="$fix/.claude/worktrees/phase-a"
"$SEED" "$phase"
task "$fix" a1 alpha
wt="$phase/.claude/worktrees/a1"
check "t8: precondition: task seeded the straggler" test -f "$wt/$MEM/s.md"
finish "$fix" a1 && rc=0 || rc=$?
check_eq "t8: task finishes (merge, clear, bare remove)" "0" "$rc"
check_eq "t8: phase branch carries the task's note" "alpha" "$(git -C "$phase" show HEAD:"$MEM/alpha.md" 2>/dev/null || true)"
check_eq "t8: straggler not committed by the task" "" "$(git -C "$phase" ls-files -- "$MEM/s.md")"
check_eq "t8: phase worktree keeps its straggler copy" "straggler" "$(cat "$phase/$MEM/s.md")"

# Test 9: the task edited a straggler the phase worktree also holds
# untracked. The task's version replaces the phase worktree's copy, so the
# phase PR ships the edit rather than the stale copy.
fix="$(new_fixture t9 tracked union)"
echo "straggler" > "$fix/$MEM/s.md"
# An older seed, as in practice: bash 3.2's -nt compares whole seconds.
touch -t 202001010000 "$fix/$MEM/s.md"
phase="$fix/.claude/worktrees/phase-a"
"$SEED" "$phase"
task "$fix" a1 alpha
wt="$phase/.claude/worktrees/a1"
echo "edited by a1" > "$wt/$MEM/s.md"
out="$("$SCRIPT" "$wt" "chore(a1): agent memory" "$phase" 2>&1)" && rc=0 || rc=$?
check_eq "t9: exits 0" "0" "$rc"
check_eq "t9: phase worktree's copy updated" "edited by a1" "$(cat "$phase/$MEM/s.md")"
check "t9: names the updated copy" grep -q "s.md" <<<"$out"
check_eq "t9: straggler still uncommitted on the task branch" "" "$(git -C "$wt" ls-files -- "$MEM/s.md")"
check "t9: merge succeeds" git -C "$phase" merge -q --no-edit a1

# Test 10: resume. A re-seeded phase worktree already holds the task's own
# note untracked (synced to main, then seeded back): the index pointer is
# committed, the note stays with the phase worktree, and the merge lands.
fix="$(new_fixture t10 tracked union)"
phase="$fix/.claude/worktrees/phase-a"
task "$fix" a1 alpha
wt="$phase/.claude/worktrees/a1"
"$SYNC" "$wt"
"$SEED" "$phase"
check "t10: precondition: phase worktree holds the note untracked" test -f "$phase/$MEM/alpha.md"
finish "$fix" a1 && rc=0 || rc=$?
check_eq "t10: task finishes" "0" "$rc"
check "t10: pointer reached the phase branch" grep -qxF -- "- [alpha](alpha.md)" <(git -C "$phase" show HEAD:"$MEM/MEMORY.md")
check_eq "t10: note kept in the phase worktree" "alpha" "$(cat "$phase/$MEM/alpha.md")"

# Test 11: names git would quote (non-ASCII) or glob (brackets): a held
# straggler is still recognised, and a new note is committed alone.
fix="$(new_fixture t11 tracked union)"
echo "held" > "$fix/$MEM/café.md"
phase="$fix/.claude/worktrees/phase-a"
"$SEED" "$phase"
task "$fix" a1 alpha
wt="$phase/.claude/worktrees/a1"
echo "bracket" > "$wt/$MEM/[x].md"
echo "plain" > "$wt/$MEM/x.md"
finish "$fix" a1 && rc=0 || rc=$?
check_eq "t11: task finishes" "0" "$rc"
check_eq "t11: held non-ASCII straggler not committed" "" "$(git -C "$phase" ls-files -- "$MEM/café.md")"
check_eq "t11: bracketed note committed" "bracket" "$(git -C "$phase" show HEAD:"$MEM/[x].md" 2>/dev/null || true)"

# Test 12: Catch Up (orchestrate parallel-phases.md). Sibling phases B, C and
# D were seeded with main's straggler. C commits it with its PR (pr-create
# stages memory) and merges into integrate. D, rebasing as Catch Up did
# before this fix, aborts on its untracked copy; B commits its memory first
# (no target) and rebases cleanly.
fix="$(new_fixture t12 tracked union)"
echo "straggler" > "$fix/$MEM/s.md"
git -C "$fix" branch integrate
for l in b c d; do
  git -C "$fix" worktree add -q "$fix/.claude/worktrees/phase-$l" -b "phase-$l" integrate
  "$SEED" "$fix/.claude/worktrees/phase-$l"
  echo "$l" > "$fix/.claude/worktrees/phase-$l/$l.txt"
  git -C "$fix/.claude/worktrees/phase-$l" add "$l.txt"
  git -C "$fix/.claude/worktrees/phase-$l" commit -qm "phase $l"
done
"$SCRIPT" "$fix/.claude/worktrees/phase-c" "chore(phase-c): agent memory" >/dev/null
check_eq "t12: C's PR carries the straggler" "straggler" "$(git -C "$fix/.claude/worktrees/phase-c" show HEAD:"$MEM/s.md" 2>/dev/null || true)"
git -C "$fix" branch -f integrate phase-c
out="$(git -C "$fix/.claude/worktrees/phase-d" rebase integrate 2>&1)" && rc=0 || rc=$?
check "t12: without the commit, Catch Up's rebase aborts" test "$rc" -ne 0
check "t12: on the untracked straggler" grep -q "untracked working tree files would be overwritten" <<<"$out"
b="$fix/.claude/worktrees/phase-b"
out="$("$SCRIPT" "$b" "chore(phase-b): agent memory" 2>&1)" && rc=0 || rc=$?
check_eq "t12: B's memory commit exits 0" "0" "$rc"
check "t12: B's rebase succeeds" git -C "$b" rebase -q integrate
check "t12: B now sits on integrate" git -C "$b" merge-base --is-ancestor integrate HEAD
check_eq "t12: B is clean" "" "$(git -C "$b" status --porcelain)"
check_eq "t12: straggler content intact" "straggler" "$(cat "$b/$MEM/s.md")"

# Test 13: without merge=union, two tasks' index lines conflict when the
# second merges into the phase. The memory commit warns, naming the fix,
# before the merge stops; with the attribute it stays quiet.
fix="$(new_fixture t13 tracked)"
task "$fix" a1 alpha
task "$fix" a2 beta
phase="$fix/.claude/worktrees/phase-a"
out="$("$SCRIPT" "$phase/.claude/worktrees/a1" "chore(a1): agent memory" "$phase" 2>&1)" && rc=0 || rc=$?
check_eq "t13: still commits" "0" "$rc"
check "t13: warns that merge=union is missing" grep -q "WARN: .*MEMORY.md has no merge=union" <<<"$out"
check "t13: names the .gitattributes line" grep -qF '.claude/agent-memory/**/MEMORY.md merge=union' <<<"$out"
"$SCRIPT" "$phase/.claude/worktrees/a2" "chore(a2): agent memory" "$phase" >/dev/null 2>&1
git -C "$phase" merge -q --no-edit a1 >/dev/null 2>&1
check "t13: the second task's merge conflicts on the index, as warned" test "$(git -C "$phase" merge -q --no-edit a2 >/dev/null 2>&1; echo $?)" -ne 0
fix="$(new_fixture t13u tracked union)"
task "$fix" a1 alpha
phase="$fix/.claude/worktrees/phase-a"
out="$("$SCRIPT" "$phase/.claude/worktrees/a1" "chore(a1): agent memory" "$phase" 2>&1)"
check "t13: no warning with merge=union" test -z "$(grep WARN <<<"$out" || true)"

# Test 14: two tasks both seeded with a straggler the phase worktree holds
# untracked; a1 edits it, a2 doesn't. Finishing a1 then a2, the phase keeps
# a1's edit: a2's unedited seed copy isn't newer, so it doesn't replace it.
fix="$(new_fixture t14 tracked union)"
echo "seed original" > "$fix/$MEM/s.md"
touch -t 202001010000 "$fix/$MEM/s.md"
phase="$fix/.claude/worktrees/phase-a"
"$SEED" "$phase"
task "$fix" a1 alpha
task "$fix" a2 beta
echo "edited by a1" > "$phase/.claude/worktrees/a1/$MEM/s.md"
finish "$fix" a1 && rc=0 || rc=$?
check_eq "t14: a1 finishes" "0" "$rc"
check_eq "t14: phase holds a1's edit" "edited by a1" "$(cat "$phase/$MEM/s.md")"
finish "$fix" a2 && rc=0 || rc=$?
check_eq "t14: a2 finishes" "0" "$rc"
check_eq "t14: a2's unedited copy didn't replace the edit" "edited by a1" "$(cat "$phase/$MEM/s.md")"

# Test 15: agent y's index is untracked in main (a new agent), so seed held
# it in the phase worktree and both tasks. Each task indexes its own note
# there; finishing both, the phase worktree's index keeps both pointers,
# whichever finishes first.
fix="$(new_fixture t15 tracked union)"
Y=".claude/agent-memory/agent-y"
mkdir -p "$fix/$Y"
printf '# Y\n' > "$fix/$Y/MEMORY.md"
phase="$fix/.claude/worktrees/phase-a"
"$SEED" "$phase"
for id in a1 a2; do
  task "$fix" "$id" "n$id"
  echo "y$id" > "$phase/.claude/worktrees/$id/$Y/y$id.md"
  echo "- [y$id](y$id.md)" >> "$phase/.claude/worktrees/$id/$Y/MEMORY.md"
done
finish "$fix" a2 && rc=0 || rc=$?
check_eq "t15: a2 finishes" "0" "$rc"
finish "$fix" a1 && rc=0 || rc=$?
check_eq "t15: a1 finishes" "0" "$rc"
check_eq "t15: held index keeps both pointers" "1 1" "$(grep -cxF -- '- [ya1](ya1.md)' "$phase/$Y/MEMORY.md") $(grep -cxF -- '- [ya2](ya2.md)' "$phase/$Y/MEMORY.md")"
check_eq "t15: held index stays untracked" "" "$(git -C "$phase" ls-files -- "$Y/MEMORY.md")"

# Test 16: a run stopped after the memory commit, before the merge; the
# resume re-seeded the phase worktree, which now holds the task's committed
# note untracked. Re-running removes that identical copy so the merge lands.
fix="$(new_fixture t16 tracked union)"
phase="$fix/.claude/worktrees/phase-a"
task "$fix" a1 alpha
wt="$phase/.claude/worktrees/a1"
"$SCRIPT" "$wt" "chore(a1): agent memory" "$phase" >/dev/null
"$SEED" "$phase"
check "t16: precondition: phase re-seeded with the committed note" test -f "$phase/$MEM/alpha.md"
out="$("$SCRIPT" "$wt" "chore(a1): agent memory" "$phase" 2>&1)" && rc=0 || rc=$?
check_eq "t16: re-run exits 0" "0" "$rc"
check "t16: reports the removed copy" grep -q "REMOVED untracked .*alpha.md" <<<"$out"
check "t16: merge lands" git -C "$phase" merge -q --no-edit a1

# Test 17: the implementer committed a seeded straggler itself (git add -A):
# the phase worktree's identical untracked copy is removed, so the merge
# lands; a differing copy is left and named.
fix="$(new_fixture t17 tracked union)"
echo "straggler" > "$fix/$MEM/s.md"
echo "other" > "$fix/$MEM/o.md"
phase="$fix/.claude/worktrees/phase-a"
"$SEED" "$phase"
task "$fix" a1 alpha
wt="$phase/.claude/worktrees/a1"
git -C "$wt" add -A
git -C "$wt" commit -qm "a1: add all"
echo "phase edit" > "$phase/$MEM/o.md"
out="$("$SCRIPT" "$wt" "chore(a1): agent memory" "$phase" 2>&1)" && rc=0 || rc=$?
check_eq "t17: exits 0" "0" "$rc"
check "t17: identical copy removed" test ! -e "$phase/$MEM/s.md"
check_eq "t17: differing copy left" "phase edit" "$(cat "$phase/$MEM/o.md")"
check "t17: names the differing copy" grep -q "WARN: .*o.md is untracked and differs" <<<"$out"

# Test 18: a held note edited in the phase worktree, then edited later in
# the task: the task's copy replaces it, and the phase edit is saved first.
fix="$(new_fixture t18 tracked union)"
echo "seed" > "$fix/$MEM/s.md"
touch -t 202001010000 "$fix/$MEM/s.md"
phase="$fix/.claude/worktrees/phase-a"
"$SEED" "$phase"
task "$fix" a1 alpha
wt="$phase/.claude/worktrees/a1"
echo "phase edit" > "$phase/$MEM/s.md"
touch -t 202101010000 "$phase/$MEM/s.md"
echo "task edit" > "$wt/$MEM/s.md"
out="$("$SCRIPT" "$wt" "chore(a1): agent memory" "$phase" 2>&1)" && rc=0 || rc=$?
check_eq "t18: exits 0" "0" "$rc"
check_eq "t18: phase copy now the task's" "task edit" "$(cat "$phase/$MEM/s.md")"
bak="$(git -C "$phase" rev-parse --absolute-git-dir)/caliper-commit-memory/$MEM/s.md"
check_eq "t18: phase edit saved" "phase edit" "$(cat "$bak" 2>/dev/null || true)"
check "t18: names where it is saved" grep -qF "$bak" <<<"$out"

# Test 19: a held index is merged per pointer, as sync merges main's. Task a1
# rewords a pointer along with its note; a2, seeded before a1 finished,
# appends its own. a1's reworded line replaces the phase's in place, once,
# and a2's stale seeded copy of it doesn't undo the reword.
fix="$(new_fixture t19 tracked union)"
Y=".claude/agent-memory/agent-y"
mkdir -p "$fix/$Y"
printf '# Y\n- [ym](ym.md) — old\n- [yn](yn.md) — old\n' > "$fix/$Y/MEMORY.md"
echo "ym" > "$fix/$Y/ym.md"
echo "yn" > "$fix/$Y/yn.md"
touch -t 202001010000 "$fix/$Y/ym.md" "$fix/$Y/yn.md" "$fix/$Y/MEMORY.md"
phase="$fix/.claude/worktrees/phase-a"
"$SEED" "$phase"
task "$fix" a1 na1
task "$fix" a2 na2
wt1="$phase/.claude/worktrees/a1" wt2="$phase/.claude/worktrees/a2"
# Two rewords, so the second contested key is exercised too.
echo "ym, edited" > "$wt1/$Y/ym.md"
echo "yn, edited" > "$wt1/$Y/yn.md"
sed -i.bak 's/— old/— new/' "$wt1/$Y/MEMORY.md" && rm -f "$wt1/$Y/MEMORY.md.bak"
echo "- [ya2](ya2.md)" >> "$wt2/$Y/MEMORY.md"
echo "ya2" > "$wt2/$Y/ya2.md"
finish "$fix" a1 && rc=0 || rc=$?
check_eq "t19: a1 finishes" "0" "$rc"
check_eq "t19: a1's reworded pointers reach the phase index once, in place" \
  "$(printf '# Y\n- [ym](ym.md) — new\n- [yn](yn.md) — new')" "$(cat "$phase/$Y/MEMORY.md")"
finish "$fix" a2 && rc=0 || rc=$?
check_eq "t19: a2 finishes" "0" "$rc"
check_eq "t19: a2's stale lines didn't undo the rewords; its pointer appended" \
  "$(printf '# Y\n- [ym](ym.md) — new\n- [yn](yn.md) — new\n- [ya2](ya2.md)')" "$(cat "$phase/$Y/MEMORY.md")"
check_eq "t19: held index stays untracked" "" "$(git -C "$phase" ls-files -- "$Y/MEMORY.md")"

# Test 20: a held index the task didn't change is left byte-identical.
fix="$(new_fixture t20 tracked union)"
mkdir -p "$fix/$Y"
printf '# Y\n- [yn](yn.md) — old\n' > "$fix/$Y/MEMORY.md"
phase="$fix/.claude/worktrees/phase-a"
"$SEED" "$phase"
task "$fix" a1 na1
touch -t 202001010000 "$phase/$Y/MEMORY.md"
sum0="$(cksum < "$phase/$Y/MEMORY.md")"
finish "$fix" a1 && rc=0 || rc=$?
check_eq "t20: a1 finishes" "0" "$rc"
check_eq "t20: held index byte-identical" "$sum0" "$(cksum < "$phase/$Y/MEMORY.md")"
check "t20: held index not rewritten" test ! "$phase/$Y/MEMORY.md" -nt "$fix/app.txt"

# Test 21: a .sync.* temp file a crashed sync or normalize left behind is
# litter, never committed.
fix="$(new_fixture t21 tracked union)"
phase="$fix/.claude/worktrees/phase-a"
task "$fix" a1 alpha
wt="$phase/.claude/worktrees/a1"
echo litter > "$wt/$MEM/.sync.normalize.999"
"$SCRIPT" "$wt" "chore(a1): agent memory" "$phase" >/dev/null 2>&1 && rc=0 || rc=$?
check_eq "t21: exits 0" "0" "$rc"
check "t21: the note is committed" git -C "$wt" cat-file -e "HEAD:$MEM/alpha.md"
check_eq "t21: the temp file is not" "" "$(git -C "$wt" ls-files -- "$MEM/.sync.normalize.999")"

echo ""
echo "Passed: $pass, Failed: $fail"
[[ "$fail" -eq 0 ]]
