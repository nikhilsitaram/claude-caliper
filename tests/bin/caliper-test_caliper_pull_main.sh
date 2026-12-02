#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$REPO_ROOT/bin/caliper-pull-main"

pass=0
fail=0
TMPDIR_BASE="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_BASE"' EXIT

# Isolate from the host's git config (pull.rebase, excludesfile, signing).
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

MEM=".claude/agent-memory/agent-x"

mtime() { stat -f %m "$1" 2>/dev/null || stat -c %Y "$1"; }

# $fix/origin.git (bare), $fix/main (the main checkout under test, tracking
# origin/main) and $fix/other (where "merged PRs" land). Memory is tracked.
# With "union", MEMORY.md gets the merge=union attribute.
new_fixture() {
  local fix="$TMPDIR_BASE/$1"
  mkdir -p "$fix"
  fix="$(cd "$fix" && pwd -P)"
  git init -q --bare "$fix/origin.git"
  git clone -q "$fix/origin.git" "$fix/main" 2>/dev/null
  mkdir -p "$fix/main/$MEM"
  printf '# Index\n- [old](old.md)\n' > "$fix/main/$MEM/MEMORY.md"
  echo "old" > "$fix/main/$MEM/old.md"
  if [[ "${2:-}" == union ]]; then
    echo '.claude/agent-memory/**/MEMORY.md merge=union' > "$fix/main/.gitattributes"
  fi
  git -C "$fix/main" add -A
  git -C "$fix/main" commit -qm init
  git -C "$fix/main" push -q -u origin main 2>/dev/null
  git clone -q "$fix/origin.git" "$fix/other"
  echo "$fix"
}

# Land a commit on origin from the other clone: append $1 to MEMORY.md and,
# with $2/$3, add file $2 holding $3.
upstream_commit() {
  local fix="$1" line="$2" file="${3:-}" body="${4:-}"
  git -C "$fix/other" pull -q --rebase
  echo "$line" >> "$fix/other/$MEM/MEMORY.md"
  [[ -n "$file" ]] && printf '%s\n' "$body" > "$fix/other/$MEM/$file"
  git -C "$fix/other" add -A
  git -C "$fix/other" commit -qm "upstream: $line"
  git -C "$fix/other" push -q origin main 2>/dev/null
}

run_in() {
  local dir="$1"; shift
  (cd "$dir" && "$@")
}

# Test 1: the back-merge appended the same index line upstream just committed:
# the pull lands and main ends clean.
fix="$(new_fixture t1)"
upstream_commit "$fix" "- [a](a.md)"
echo "- [a](a.md)" >> "$fix/main/$MEM/MEMORY.md"
check "t1: exits 0" run_in "$fix/main" "$SCRIPT"
check_eq "t1: main at origin's tip" "$(git -C "$fix/origin.git" rev-parse main)" "$(git -C "$fix/main" rev-parse HEAD)"
check_eq "t1: main is clean" "" "$(git -C "$fix/main" status --porcelain)"

# Test 2: an untracked note the back-merge dropped in main, byte-identical to
# the one upstream adds, is removed so the pull lands.
fix="$(new_fixture t2)"
upstream_commit "$fix" "- [n](n.md)" n.md "the note"
echo "- [n](n.md)" >> "$fix/main/$MEM/MEMORY.md"
echo "the note" > "$fix/main/$MEM/n.md"
out="$(run_in "$fix/main" "$SCRIPT" 2>&1)" && rc=0 || rc=$?
check_eq "t2: exits 0" "0" "$rc"
check_eq "t2: main at origin's tip" "$(git -C "$fix/origin.git" rev-parse main)" "$(git -C "$fix/main" rev-parse HEAD)"
check_eq "t2: note present, now tracked" "the note" "$(git -C "$fix/main" show HEAD:"$MEM/n.md")"
check_eq "t2: main is clean" "" "$(git -C "$fix/main" status --porcelain)"
check "t2: reports the removal" grep -q "REMOVED untracked .*n.md" <<<"$out"

# Test 3: an untracked note that differs from upstream's is left alone; the
# pull aborts non-zero and the local index change survives.
fix="$(new_fixture t3)"
upstream_commit "$fix" "- [n](n.md)" n.md "upstream note"
echo "- [mine](mine.md)" >> "$fix/main/$MEM/MEMORY.md"
echo "local note" > "$fix/main/$MEM/n.md"
before="$(git -C "$fix/main" rev-parse HEAD)"
out="$(run_in "$fix/main" "$SCRIPT" 2>&1)" && rc=0 || rc=$?
check "t3: exits non-zero" test "$rc" -ne 0
check_eq "t3: local note intact" "local note" "$(cat "$fix/main/$MEM/n.md")"
check_eq "t3: HEAD unchanged" "$before" "$(git -C "$fix/main" rev-parse HEAD)"
check "t3: local index change survives" grep -qxF -- "- [mine](mine.md)" "$fix/main/$MEM/MEMORY.md"
check_eq "t3: no stash left behind" "" "$(git -C "$fix/main" stash list)"

# Test 4: an identical note removed before a pull that then fails (another,
# differing note collides) is put back, so main keeps it for seeding.
fix="$(new_fixture t4)"
git -C "$fix/other" pull -q --rebase
printf 'same\n' > "$fix/other/$MEM/same.md"
printf 'theirs\n' > "$fix/other/$MEM/diff.md"
git -C "$fix/other" add -A
git -C "$fix/other" commit -qm "two notes"
git -C "$fix/other" push -q origin main 2>/dev/null
printf 'same\n' > "$fix/main/$MEM/same.md"
printf 'mine\n' > "$fix/main/$MEM/diff.md"
touch -t 202001010000 "$fix/main/$MEM/same.md"
out="$(run_in "$fix/main" "$SCRIPT" 2>&1)" && rc=0 || rc=$?
check "t4: exits non-zero" test "$rc" -ne 0
check_eq "t4: identical note restored" "same" "$(cat "$fix/main/$MEM/same.md" 2>/dev/null || true)"
check_eq "t4: restored note keeps its mtime" "$(touch -t 202001010000 "$TMPDIR_BASE/ref" && mtime "$TMPDIR_BASE/ref")" "$(mtime "$fix/main/$MEM/same.md")"
check_eq "t4: nothing left set aside" "" "$(find "$fix/main/.git" -maxdepth 1 -name 'caliper-pull-main.*')"
check_eq "t4: differing note intact" "mine" "$(cat "$fix/main/$MEM/diff.md")"

# Test 5: different lines appended on both sides, no merge=union: the
# autostash pop conflicts. git exits 0 here, so the helper must not.
fix="$(new_fixture t5)"
upstream_commit "$fix" "- [up](up.md)"
echo "- [local](local.md)" >> "$fix/main/$MEM/MEMORY.md"
out="$(run_in "$fix/main" "$SCRIPT" 2>&1)" && rc=0 || rc=$?
check "t5: exits non-zero on an autostash conflict" test "$rc" -ne 0
check "t5: names the kept stash" grep -q "stash@{0}" <<<"$out"
check "t5: names the conflicted file" grep -q "$MEM/MEMORY.md" <<<"$out"
check "t5: the stash is kept" test -n "$(git -C "$fix/main" stash list)"
# Re-run with the conflict still unresolved: refuse up front, pointing at it.
out="$(run_in "$fix/main" "$SCRIPT" 2>&1)" && rc=0 || rc=$?
check "t5: re-run with the conflict unresolved exits non-zero" test "$rc" -ne 0
check "t5: re-run names the unresolved conflict" grep -q "unresolved conflict from a previous pull" <<<"$out"
check "t5: re-run names the kept stash" grep -q "stash@{0}" <<<"$out"

# Test 6: the same conflict with merge=union resolves cleanly.
fix="$(new_fixture t6 union)"
upstream_commit "$fix" "- [up](up.md)"
echo "- [local](local.md)" >> "$fix/main/$MEM/MEMORY.md"
check "t6: exits 0" run_in "$fix/main" "$SCRIPT"
check "t6: upstream line present" grep -qxF -- "- [up](up.md)" "$fix/main/$MEM/MEMORY.md"
check "t6: local line kept" grep -qxF -- "- [local](local.md)" "$fix/main/$MEM/MEMORY.md"
check_eq "t6: no unmerged paths" "" "$(git -C "$fix/main" ls-files -u)"
check_eq "t6: no stash left behind" "" "$(git -C "$fix/main" stash list)"

# Test 7: untracked notes upstream doesn't add, and files outside agent
# memory, are never removed.
fix="$(new_fixture t7)"
git -C "$fix/other" pull -q --rebase
echo "x" > "$fix/other/notes.txt"
git -C "$fix/other" add -A
git -C "$fix/other" commit -qm "notes"
git -C "$fix/other" push -q origin main 2>/dev/null
echo "local only" > "$fix/main/$MEM/local.md"
echo "x" > "$fix/main/notes.txt"
out="$(run_in "$fix/main" "$SCRIPT" 2>&1)" && rc=0 || rc=$?
check "t7: exits non-zero (non-memory collision)" test "$rc" -ne 0
check "t7: identical non-memory file not removed" test -f "$fix/main/notes.txt"
check_eq "t7: local-only note untouched" "local only" "$(cat "$fix/main/$MEM/local.md")"

# Test 8: nothing incoming, nothing dirty: a no-op success.
fix="$(new_fixture t8)"
check "t8: exits 0 when already up to date" run_in "$fix/main" "$SCRIPT"

# Test 9: a rebase stopped partway (main has its own commit) is refused up
# front with a pointer to finish or abort it.
fix="$(new_fixture t9)"
upstream_commit "$fix" "- [up](up.md)"
echo "- [mine](mine.md)" >> "$fix/main/$MEM/MEMORY.md"
git -C "$fix/main" commit -qam "local commit on main"
run_in "$fix/main" git pull -q --rebase >/dev/null 2>&1 || true
check "t9: precondition: a rebase is in progress" test -d "$(git -C "$fix/main" rev-parse --path-format=absolute --git-path rebase-merge)"
out="$(run_in "$fix/main" "$SCRIPT" 2>&1)" && rc=0 || rc=$?
check "t9: exits non-zero" test "$rc" -ne 0
check "t9: points at the in-progress rebase" grep -q "rebase --abort" <<<"$out"

# Test 10: the whole chain with the real producers. A worktree's subagent
# indexes a note; sync, clear and a bare remove persist it into main (dirty
# tracked index + untracked note); upstream lands a different index line; the
# pull's autostash conflicts (no merge=union) and exits non-zero; a fresh
# worktree still gets a marker-free index (its checkout's tracked copy, which
# seed never overwrites; seed's own t11 covers the untracked-repo warning).
fix="$(new_fixture t10)"
git -C "$fix/main" worktree add -q "$fix/main/wt" -b pane
"$REPO_ROOT/bin/seed-agent-memory" "$fix/main/wt"
echo "lesson" > "$fix/main/wt/$MEM/lesson.md"
echo "- [lesson](lesson.md)" >> "$fix/main/wt/$MEM/MEMORY.md"
check "t10: clear-worktree-scratch succeeds" run_in "$fix/main" "$REPO_ROOT/bin/clear-worktree-scratch" "$fix/main/wt"
check "t10: bare worktree remove succeeds" git -C "$fix/main" worktree remove "$fix/main/wt"
check "t10: main's index got the worktree's line" grep -qxF -- "- [lesson](lesson.md)" "$fix/main/$MEM/MEMORY.md"
upstream_commit "$fix" "- [other](other.md)"
out="$(run_in "$fix/main" "$SCRIPT" 2>&1)" && rc=0 || rc=$?
check_eq "t10: pull exits 3 on the autostash conflict" "3" "$rc"
check_eq "t10: main at origin's tip" "$(git -C "$fix/origin.git" rev-parse main)" "$(git -C "$fix/main" rev-parse HEAD)"
git -C "$fix/main" worktree add -q "$fix/main/wt2" -b pane2 2>/dev/null
check "t10: seed into a fresh worktree succeeds" "$REPO_ROOT/bin/seed-agent-memory" "$fix/main/wt2"
check_eq "t10: fresh worktree's index is the committed one" "$(git -C "$fix/main" show HEAD:"$MEM/MEMORY.md")" "$(cat "$fix/main/wt2/$MEM/MEMORY.md")"
check "t10: fresh worktree's index has no markers" bash -c "! grep -q '^<<<<<<< ' '$fix/main/wt2/$MEM/MEMORY.md'"
check "t10: the untracked note is still seeded" test -f "$fix/main/wt2/$MEM/lesson.md"

echo ""
echo "Passed: $pass, Failed: $fail"
[[ "$fail" -eq 0 ]]
