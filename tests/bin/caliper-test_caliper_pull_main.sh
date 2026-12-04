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

mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }  # GNU first: GNU `stat -f` means --file-system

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

# aside_dir <git dir>: the set-aside directory a run left (empty if none).
aside_dir() { find "$1" -maxdepth 1 -name 'caliper-pull-main.*' ! -name '*.pre.*' | head -1; }

# Test 3 (issue #364): an untracked note that differs from upstream's is set
# aside and kept, named, since in the main checkout it may be the only copy;
# the pull lands and the local index change survives.
fix="$(new_fixture t3 union)"
upstream_commit "$fix" "- [n](n.md)" n.md "upstream note"
echo "- [mine](mine.md)" >> "$fix/main/$MEM/MEMORY.md"
echo "local note" > "$fix/main/$MEM/n.md"
# exec keeps the PID, so the pid file holds the run's $$.
out="$(run_in "$fix/main" bash -c 'echo $$ > "$1"; exec "$0"' "$SCRIPT" "$fix/pid" 2>&1)" && rc=0 || rc=$?
check_eq "t3: exits 0" "0" "$rc"
check_eq "t3: main at origin's tip" "$(git -C "$fix/origin.git" rev-parse main)" "$(git -C "$fix/main" rev-parse HEAD)"
check_eq "t3: upstream's note in place" "upstream note" "$(cat "$fix/main/$MEM/n.md")"
check "t3: reports the differing copy set aside" grep -q "REMOVED untracked .*n.md (differs" <<<"$out"
check "t3: reports it kept" grep -q "KEPT set-aside notes in" <<<"$out"
aside="$(aside_dir "$fix/main/.git")"
check_eq "t3: local copy kept in the set-aside dir" "local note" "$(cat "$aside/$MEM/n.md" 2>/dev/null || true)"
check "t3: names where it is" grep -qF "$aside" <<<"$out"
check "t3: the kept dir isn't named by PID (a reused PID would reach it)" test "$(basename "$aside")" != "caliper-pull-main.$(cat "$fix/pid")"
upstream_commit "$fix" "- [later](later.md)"
run_in "$fix/main" "$SCRIPT" >/dev/null 2>&1 && rc=0 || rc=$?
check_eq "t3: a later pull with nothing to set aside exits 0" "0" "$rc"
check_eq "t3: ... and leaves the kept copy alone" "local note" "$(cat "$aside/$MEM/n.md" 2>/dev/null || true)"
check_eq "t3: ... and makes no set-aside dir of its own" "1" "$(find "$fix/main/.git" -maxdepth 1 -name 'caliper-pull-main.*' ! -name '*.pre.*' | wc -l | tr -d ' ')"
check "t3: local index change survives" grep -qxF -- "- [mine](mine.md)" "$fix/main/$MEM/MEMORY.md"
check_eq "t3: no stash left behind" "" "$(git -C "$fix/main" stash list)"

# Test 4: identical and differing notes set aside before a pull that then
# fails (an untracked file outside agent memory collides) are put back, with
# their mtimes, so main keeps them for seeding.
fix="$(new_fixture t4)"
git -C "$fix/other" pull -q --rebase
printf 'same\n' > "$fix/other/$MEM/same.md"
printf 'theirs\n' > "$fix/other/$MEM/diff.md"
printf 'theirs\n' > "$fix/other/blocker.txt"
git -C "$fix/other" add -A
git -C "$fix/other" commit -qm "two notes and a blocker"
git -C "$fix/other" push -q origin main 2>/dev/null
printf 'same\n' > "$fix/main/$MEM/same.md"
printf 'mine\n' > "$fix/main/$MEM/diff.md"
printf 'mine\n' > "$fix/main/blocker.txt"
touch -t 202001010000 "$fix/main/$MEM/same.md" "$fix/main/$MEM/diff.md"
before="$(git -C "$fix/main" rev-parse HEAD)"
out="$(run_in "$fix/main" "$SCRIPT" 2>&1)" && rc=0 || rc=$?
ref_mtime="$(touch -t 202001010000 "$TMPDIR_BASE/ref" && mtime "$TMPDIR_BASE/ref")"
check "t4: exits non-zero" test "$rc" -ne 0
check_eq "t4: HEAD unchanged" "$before" "$(git -C "$fix/main" rev-parse HEAD)"
check "t4: precondition: no rebase left in progress" test ! -d "$(git -C "$fix/main" rev-parse --path-format=absolute --git-path rebase-merge)"
check_eq "t4: identical note restored" "same" "$(cat "$fix/main/$MEM/same.md" 2>/dev/null || true)"
check_eq "t4: restored note keeps its mtime" "$ref_mtime" "$(mtime "$fix/main/$MEM/same.md")"
check_eq "t4: differing note restored" "mine" "$(cat "$fix/main/$MEM/diff.md" 2>/dev/null || true)"
check_eq "t4: restored differing note keeps its mtime" "$ref_mtime" "$(mtime "$fix/main/$MEM/diff.md")"
check_eq "t4: nothing left set aside" "" "$(aside_dir "$fix/main/.git")"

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
check "t5: suggests the merge=union line for a conflicted index" grep -q "merge=union" <<<"$out"
# Re-run with the conflict still unresolved: refuse up front, pointing at it.
out="$(run_in "$fix/main" "$SCRIPT" 2>&1)" && rc=0 || rc=$?
check "t5: re-run with the conflict unresolved exits non-zero" test "$rc" -ne 0
check "t5: re-run names the unresolved conflict" grep -q "ERROR: unresolved conflict in" <<<"$out"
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

# Test 6b: with merge=union, the same index lines appended in a different
# order on each side (parallel panes' back-merges vs the merged PRs) union
# into duplicates; the helper de-duplicates the index, so main ends clean.
fix="$(new_fixture t6b union)"
upstream_commit "$fix" "- [b](b.md)"
upstream_commit "$fix" "- [a](a.md)"
echo "- [a](a.md)" >> "$fix/main/$MEM/MEMORY.md"
echo "- [b](b.md)" >> "$fix/main/$MEM/MEMORY.md"
check "t6b: exits 0" run_in "$fix/main" "$SCRIPT"
check_eq "t6b: no duplicate index lines" "" "$(grep -v '^[[:space:]]*$' "$fix/main/$MEM/MEMORY.md" | sort | uniq -d)"
check_eq "t6b: main is clean" "" "$(git -C "$fix/main" status --porcelain)"

# Test 6c: the dedupe only drops copies beyond HEAD's count: a line HEAD
# itself repeats (a --- separator) survives, as do trailing blank lines, and
# nothing is touched when the pull brought nothing in.
fix="$(new_fixture t6c union)"
git -C "$fix/main" pull -q --rebase
printf -- '---\n' >> "$fix/main/$MEM/MEMORY.md"
printf -- '---\n' >> "$fix/main/$MEM/MEMORY.md"
git -C "$fix/main" commit -qam "separators"
git -C "$fix/main" push -q origin main 2>/dev/null
upstream_commit "$fix" "- [b](b.md)"
upstream_commit "$fix" "- [a](a.md)"
printf -- '- [a](a.md)\n- [b](b.md)\n\n' >> "$fix/main/$MEM/MEMORY.md"
check "t6c: exits 0" run_in "$fix/main" "$SCRIPT"
check_eq "t6c: HEAD's repeated separator kept" "2" "$(grep -cx -- '---' "$fix/main/$MEM/MEMORY.md")"
check_eq "t6c: union duplicates dropped" "1" "$(grep -cxF -- '- [a](a.md)' "$fix/main/$MEM/MEMORY.md")"
check_eq "t6c: trailing blank line kept" "" "$(tail -n1 "$fix/main/$MEM/MEMORY.md")"
fix="$(new_fixture t6d)"
printf -- '- [old](old.md)\n' >> "$fix/main/$MEM/MEMORY.md"
check "t6d: exits 0 with nothing incoming" run_in "$fix/main" "$SCRIPT"
check_eq "t6d: local repeat untouched when nothing was pulled" "2" "$(grep -cxF -- '- [old](old.md)' "$fix/main/$MEM/MEMORY.md")"
fix="$(new_fixture t6e)"
git -C "$fix/other" pull -q --rebase
echo "x" > "$fix/other/unrelated.txt"
git -C "$fix/other" add -A
git -C "$fix/other" commit -qm "unrelated"
git -C "$fix/other" push -q origin main 2>/dev/null
printf -- '---\n---\n' >> "$fix/main/$MEM/MEMORY.md"
check "t6e: exits 0" run_in "$fix/main" "$SCRIPT"
check_eq "t6e: local repeats from before the pull survive" "2" "$(grep -cx -- '---' "$fix/main/$MEM/MEMORY.md")"

# Test 6f (issue #359): an earlier back-merge left a pointer's old line in
# main's working copy, and the pull brings the edited line for that target:
# upstream's line wins, so the index ends clean at HEAD's.
fix="$(new_fixture t6f union)"
upstream_commit "$fix" "- [n](n.md) — new hook (#359: edited)"
echo "- [n](n.md) — old hook" >> "$fix/main/$MEM/MEMORY.md"
check "t6f: exits 0" run_in "$fix/main" "$SCRIPT"
check_eq "t6f: one line for the target, upstream's" "- [n](n.md) — new hook (#359: edited)" "$(grep -F '](n.md)' "$fix/main/$MEM/MEMORY.md")"
check_eq "t6f: index clean" "" "$(git -C "$fix/main" status --porcelain -- "$MEM/MEMORY.md")"

# Test 6g: a local edit of a pointer the pull didn't touch survives, and the
# line it replaced doesn't come back with the union pop (upstream appended
# right after it, so the pop keeps both sides of the hunk).
fix="$(new_fixture t6g union)"
upstream_commit "$fix" "- [up](up.md)"
printf '# Index\n- [old](old.md) — reworded\n' > "$fix/main/$MEM/MEMORY.md"
check "t6g: exits 0" run_in "$fix/main" "$SCRIPT"
check_eq "t6g: local edit kept, the line it replaced gone" "- [old](old.md) — reworded" "$(grep -F '](old.md)' "$fix/main/$MEM/MEMORY.md")"
check "t6g: upstream's line added" grep -qxF -- "- [up](up.md)" "$fix/main/$MEM/MEMORY.md"

# Test 6h: a pointer upstream removed while the local copy edited it keeps
# the local edit: only a target the new HEAD still indexes yields to it.
fix="$(new_fixture t6h union)"
git -C "$fix/other" pull -q --rebase
printf '# Index\n' > "$fix/other/$MEM/MEMORY.md"
git -C "$fix/other" commit -qam "drop old pointer"
git -C "$fix/other" push -q origin main 2>/dev/null
printf '# Index\n- [old](old.md) — local edit\n' > "$fix/main/$MEM/MEMORY.md"
check "t6h: exits 0" run_in "$fix/main" "$SCRIPT"
check_eq "t6h: local edit of the removed pointer kept" \
  "$(printf '# Index\n- [old](old.md) — local edit')" "$(cat "$fix/main/$MEM/MEMORY.md")"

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

# Test 9b: when the pull's rebase stops partway, a note set aside before it is
# kept (and named), not deleted: the advised rebase --abort would remove the
# upstream copy now in the tree.
fix="$(new_fixture t9b)"
upstream_commit "$fix" "- [up](up.md)" n.md "the note"
echo "- [mine](mine.md)" >> "$fix/main/$MEM/MEMORY.md"
git -C "$fix/main" commit -qam "local commit on main"
echo "the note" > "$fix/main/$MEM/n.md"
out="$(run_in "$fix/main" "$SCRIPT" 2>&1)" && rc=0 || rc=$?
check "t9b: exits non-zero (rebase stopped)" test "$rc" -ne 0
aside="$(aside_dir "$fix/main/.git")"
check "t9b: set-aside note kept" test -f "$aside/$MEM/n.md"
check "t9b: names where it is" grep -qF "$aside" <<<"$out"

# Test 9c: the same for a differing copy (issue #364): kept, named.
fix="$(new_fixture t9c)"
upstream_commit "$fix" "- [up](up.md)" n.md "upstream note"
echo "- [mine](mine.md)" >> "$fix/main/$MEM/MEMORY.md"
git -C "$fix/main" commit -qam "local commit on main"
echo "local note" > "$fix/main/$MEM/n.md"
out="$(run_in "$fix/main" "$SCRIPT" 2>&1)" && rc=0 || rc=$?
check "t9c: exits non-zero (rebase stopped)" test "$rc" -ne 0
aside="$(aside_dir "$fix/main/.git")"
check_eq "t9c: differing copy kept" "local note" "$(cat "$aside/$MEM/n.md" 2>/dev/null || true)"
check "t9c: names where it is" grep -qF "$aside" <<<"$out"

# Test 10: the whole tracked-memory chain with the real producers. A pane's
# subagent writes a note and indexes it; the SubagentStop sync back-merges both
# into main (dirty index + untracked note); the pane commits them with its PR,
# so clear + a bare remove succeed; the PR merges upstream; the pull drops the
# identical untracked note, the autostash re-applies cleanly, and main ends
# clean at origin's tip. A fresh worktree then seeds clean.
fix="$(new_fixture t10)"
git -C "$fix/main" worktree add -q "$fix/main/wt" -b pane
"$REPO_ROOT/bin/seed-agent-memory" "$fix/main/wt"
check_eq "t10: seeded worktree starts clean" "" "$(git -C "$fix/main/wt" status --porcelain)"
echo "lesson" > "$fix/main/wt/$MEM/lesson.md"
echo "- [lesson](lesson.md)" >> "$fix/main/wt/$MEM/MEMORY.md"
"$REPO_ROOT/bin/sync-agent-memory" "$fix/main/wt"
check "t10: back-merge left main's index dirty" test -n "$(git -C "$fix/main" status --porcelain -- "$MEM/MEMORY.md")"
git -C "$fix/main/wt" add .claude/agent-memory
git -C "$fix/main/wt" commit -qm "pane: ship notes with the PR"
git -C "$fix/main/wt" push -q origin pane 2>/dev/null
check "t10: clear-worktree-scratch succeeds" run_in "$fix/main" "$REPO_ROOT/bin/clear-worktree-scratch" "$fix/main/wt"
check "t10: bare worktree remove succeeds" git -C "$fix/main" worktree remove "$fix/main/wt"
git -C "$fix/other" pull -q --rebase
git -C "$fix/other" fetch -q origin pane
git -C "$fix/other" merge -q --squash origin/pane >/dev/null
git -C "$fix/other" commit -qm "pane (#1)"
git -C "$fix/other" push -q origin main 2>/dev/null
out="$(run_in "$fix/main" "$SCRIPT" 2>&1)" && rc=0 || rc=$?
check_eq "t10: pull exits 0" "0" "$rc"
check_eq "t10: main at origin's tip" "$(git -C "$fix/origin.git" rev-parse main)" "$(git -C "$fix/main" rev-parse HEAD)"
check_eq "t10: main is clean" "" "$(git -C "$fix/main" status --porcelain -- .claude)"
git -C "$fix/main" worktree add -q "$fix/main/wt2" -b pane2 2>/dev/null
"$REPO_ROOT/bin/seed-agent-memory" "$fix/main/wt2"
check_eq "t10: fresh worktree seeds clean" "" "$(git -C "$fix/main/wt2" status --porcelain)"

# Test 11: two parallel panes through the real chain, with merge=union. Pane
# A's note is back-merged into main before B's worktree exists, so B seeds it
# and ships it too; after each PR merges, the pull leaves main clean.
fix="$(new_fixture t11 union)"
SEED="$REPO_ROOT/bin/seed-agent-memory" SYNC="$REPO_ROOT/bin/sync-agent-memory" CLEAR="$REPO_ROOT/bin/clear-worktree-scratch"
pane() {  # pane <name> <note>: seed, write + index a note, back-merge
  git -C "$fix/main" worktree add -q "$fix/main/$1" -b "$1"
  "$SEED" "$fix/main/$1"
  echo "$2" > "$fix/main/$1/$MEM/$2.md"
  echo "- [$2]($2.md)" >> "$fix/main/$1/$MEM/MEMORY.md"
  "$SYNC" "$fix/main/$1"
}
# Called in an && / || list, where set -e is off: every step returns on failure.
merge_and_clear() {  # merge_and_clear <name>: commit notes (pr-create), push, squash-merge, clean up
  git -C "$fix/main/$1" add .claude/agent-memory || return 1
  git -C "$fix/main/$1" commit -qm "$1" || return 1
  git -C "$fix/main/$1" push -q origin "$1" 2>/dev/null || return 1
  git -C "$fix/other" pull -q --rebase || return 1
  git -C "$fix/other" fetch -q origin "$1" || return 1
  git -C "$fix/other" merge -q --squash "origin/$1" >/dev/null || return 1
  git -C "$fix/other" commit -qm "$1 (#PR)" || return 1
  git -C "$fix/other" push -q origin main 2>/dev/null || return 1
  run_in "$fix/main" "$CLEAR" "$fix/main/$1" || return 1
  git -C "$fix/main" worktree remove "$fix/main/$1"
}
ship_and_merge() {  # ship_and_merge <name>: merge_and_clear, then pull
  merge_and_clear "$1" && run_in "$fix/main" "$SCRIPT" >/dev/null 2>&1
}
pane pa alpha
pane pb beta
check "t11: B seeded A's in-flight note" test -f "$fix/main/pb/$MEM/alpha.md"
ship_and_merge pa && rc=0 || rc=$?
check_eq "t11: pull after A's merge exits 0" "0" "$rc"
ship_and_merge pb && rc=0 || rc=$?
check_eq "t11: pull after B's merge exits 0" "0" "$rc"
check "t11: both worktrees removed" test ! -e "$fix/main/pa" -a ! -e "$fix/main/pb"
check_eq "t11: main at origin's tip" "$(git -C "$fix/origin.git" rev-parse main)" "$(git -C "$fix/main" rev-parse HEAD)"
check_eq "t11: main is clean" "" "$(git -C "$fix/main" status --porcelain -- .claude/agent-memory)"
check_eq "t11: each pointer indexed once" "1 1" "$(grep -cxF -- '- [alpha](alpha.md)' "$fix/main/$MEM/MEMORY.md") $(grep -cxF -- '- [beta](beta.md)' "$fix/main/$MEM/MEMORY.md")"

# Test 11b (issue #359): the issue's chain. A pane's note and pointer are
# back-merged into main; the pane then edits the pointer's hook and commits
# it with its PR; clear's sync skips the committed index (#354); after the
# merge, the pull leaves main clean with the edited line indexed once.
fix="$(new_fixture t11b union)"
git -C "$fix/main" worktree add -q "$fix/main/wt" -b wt
"$SEED" "$fix/main/wt"
echo "finding" > "$fix/main/wt/$MEM/n.md"
echo "- [n](n.md) — old hook" >> "$fix/main/wt/$MEM/MEMORY.md"
"$SYNC" "$fix/main/wt"
check "t11b: precondition: main indexes the old hook" grep -qxF -- "- [n](n.md) — old hook" "$fix/main/$MEM/MEMORY.md"
sed -i.bak 's/old hook/fixed in-PR hook/' "$fix/main/wt/$MEM/MEMORY.md" && rm -f "$fix/main/wt/$MEM/MEMORY.md.bak"
ship_and_merge wt && rc=0 || rc=$?
check_eq "t11b: clear, remove and pull succeed" "0" "$rc"
check_eq "t11b: main at origin's tip" "$(git -C "$fix/origin.git" rev-parse main)" "$(git -C "$fix/main" rev-parse HEAD)"
check_eq "t11b: main is clean" "" "$(git -C "$fix/main" status --porcelain -- .claude/agent-memory)"
check_eq "t11b: the edited pointer indexed once" "- [n](n.md) — fixed in-PR hook" "$(grep -F '](n.md)' "$fix/main/$MEM/MEMORY.md")"

# Test 11c (issue #364): the issue's chain. A pane's note is back-merged into
# main (untracked there); the pane then edits the note and commits it with its
# PR; clear's sync skips the committed note (#354), so main keeps the older
# copy; after the merge, the bare pull sets that copy aside, kept and named,
# and lands with main clean at origin's tip.
fix="$(new_fixture t11c union)"
git -C "$fix/main" worktree add -q "$fix/main/wt" -b wt
"$SEED" "$fix/main/wt"
echo "first draft" > "$fix/main/wt/$MEM/n.md"
echo "- [n](n.md)" >> "$fix/main/wt/$MEM/MEMORY.md"
"$SYNC" "$fix/main/wt"
check_eq "t11c: precondition: main holds the draft untracked" "?? $MEM/n.md" "$(git -C "$fix/main" status --porcelain -- "$MEM/n.md")"
echo "edited in-PR" > "$fix/main/wt/$MEM/n.md"
merge_and_clear wt && rc=0 || rc=$?
check_eq "t11c: clear and remove succeed" "0" "$rc"
check_eq "t11c: precondition: main still holds the older draft" "first draft" "$(cat "$fix/main/$MEM/n.md")"
out="$(run_in "$fix/main" "$SCRIPT" 2>&1)" && rc=0 || rc=$?
check_eq "t11c: pull exits 0" "0" "$rc"
check_eq "t11c: main at origin's tip" "$(git -C "$fix/origin.git" rev-parse main)" "$(git -C "$fix/main" rev-parse HEAD)"
check_eq "t11c: main is clean" "" "$(git -C "$fix/main" status --porcelain)"
check_eq "t11c: the PR's edit in place" "edited in-PR" "$(cat "$fix/main/$MEM/n.md")"
check "t11c: reports the differing copy set aside" grep -q "REMOVED untracked .*n.md (differs" <<<"$out"
check "t11c: reports it kept" grep -q "KEPT set-aside notes in" <<<"$out"
aside="$(aside_dir "$fix/main/.git")"
check_eq "t11c: the older draft kept in the set-aside dir" "first draft" "$(cat "$aside/$MEM/n.md" 2>/dev/null || true)"

# Ref form (issue #355): orchestrate fast-forwards its integration worktree
# with `caliper-pull-main origin integrate/<feature>`. The branch has no
# upstream configured, so the set-aside must compare against the fetched ref.
REF="integrate/f"
# ref_fixture <name> [union]: new_fixture, plus $REF on origin and checked out
# in $fix/main with no upstream (as orchestrate's integration worktree is).
ref_fixture() {
  local fix
  fix="$(new_fixture "$@")"
  git -C "$fix/main" push -q origin "main:$REF" 2>/dev/null
  git -C "$fix/main" fetch -q origin
  git -C "$fix/main" switch -q --no-track -c "$REF" "origin/$REF"
  git -C "$fix/other" fetch -q origin
  git -C "$fix/other" switch -q --no-track -c "$REF" "origin/$REF"
  echo "$fix"
}
# ref_commit <fix> <index line> [file body]: land a commit on origin's $REF.
ref_commit() {
  local fix="$1" line="$2" file="${3:-}" body="${4:-}"
  git -C "$fix/other" pull -q --ff-only origin "$REF"
  echo "$line" >> "$fix/other/$MEM/MEMORY.md"
  [[ -n "$file" ]] && printf '%s\n' "$body" > "$fix/other/$MEM/$file"
  git -C "$fix/other" add -A
  git -C "$fix/other" commit -qm "phase: $line"
  git -C "$fix/other" push -q origin "$REF" 2>/dev/null
}

# Test 12: a merged phase PR committed a note the integration worktree holds
# untracked (seeded from main) and an index line it holds dirty: the ref form
# sets the note aside, fast-forwards, and leaves the worktree clean.
fix="$(ref_fixture t12 union)"
ref_commit "$fix" "- [n](n.md)" n.md "the note"
echo "the note" > "$fix/main/$MEM/n.md"
echo "- [n](n.md)" >> "$fix/main/$MEM/MEMORY.md"
check "t12: precondition: no upstream configured" test -z "$(git -C "$fix/main" rev-parse -q --verify '@{u}' 2>/dev/null || true)"
out="$(run_in "$fix/main" "$SCRIPT" origin "$REF" 2>&1)" && rc=0 || rc=$?
check_eq "t12: exits 0" "0" "$rc"
check_eq "t12: at origin's $REF tip" "$(git -C "$fix/origin.git" rev-parse "$REF")" "$(git -C "$fix/main" rev-parse HEAD)"
check "t12: reports the removal" grep -q "REMOVED untracked .*n.md" <<<"$out"
check_eq "t12: worktree is clean" "" "$(git -C "$fix/main" status --porcelain)"
check_eq "t12: still on $REF" "$REF" "$(git -C "$fix/main" rev-parse --abbrev-ref HEAD)"
check_eq "t12: main branch not touched" "$(git -C "$fix/origin.git" rev-parse main)" "$(git -C "$fix/main" rev-parse main)"

# Test 13: fast-forward only. The branch diverged (a local commit) and
# tracked memory is dirty: exit non-zero with HEAD, the edit and a set-aside
# note all as they were, and no stash left behind.
fix="$(ref_fixture t13)"
ref_commit "$fix" "- [up](up.md)" n.md "the note"
echo "local" > "$fix/main/local.txt"
git -C "$fix/main" add local.txt
git -C "$fix/main" commit -qm "local commit"
echo "- [mine](mine.md)" >> "$fix/main/$MEM/MEMORY.md"
echo "the note" > "$fix/main/$MEM/n.md"
before="$(git -C "$fix/main" rev-parse HEAD)"
out="$(run_in "$fix/main" "$SCRIPT" origin "$REF" 2>&1)" && rc=0 || rc=$?
check "t13: exits non-zero on divergence" test "$rc" -ne 0
check_eq "t13: HEAD unchanged" "$before" "$(git -C "$fix/main" rev-parse HEAD)"
check "t13: dirty index edit intact" grep -qxF -- "- [mine](mine.md)" "$fix/main/$MEM/MEMORY.md"
check_eq "t13: set-aside note put back" "the note" "$(cat "$fix/main/$MEM/n.md" 2>/dev/null || true)"
check_eq "t13: no stash left behind" "" "$(git -C "$fix/main" stash list)"
check_eq "t13: nothing left set aside" "" "$(aside_dir "$fix/main/.git")"
check "t13: says it did not fast-forward" grep -q "not fast-forwarded" <<<"$out"

# Test 14: the ref form's autostash pop conflicts (no merge=union): git exits
# 0, so the helper must not, and it names the kept stash.
fix="$(ref_fixture t14)"
ref_commit "$fix" "- [up](up.md)"
echo "- [local](local.md)" >> "$fix/main/$MEM/MEMORY.md"
out="$(run_in "$fix/main" "$SCRIPT" origin "$REF" 2>&1)" && rc=0 || rc=$?
check_eq "t14: exits 3 on an autostash conflict" "3" "$rc"
check "t14: names the kept stash" grep -q "stash@{0}" <<<"$out"
check_eq "t14: fast-forwarded to $REF" "$(git -C "$fix/origin.git" rev-parse "$REF")" "$(git -C "$fix/main" rev-parse HEAD)"

# Test 15: the ref form de-duplicates index lines the union pop doubled.
fix="$(ref_fixture t15 union)"
ref_commit "$fix" "- [b](b.md)"
ref_commit "$fix" "- [a](a.md)"
printf -- '- [a](a.md)\n- [b](b.md)\n' >> "$fix/main/$MEM/MEMORY.md"
check "t15: exits 0" run_in "$fix/main" "$SCRIPT" origin "$REF"
check_eq "t15: no duplicate index lines" "" "$(grep -v '^[[:space:]]*$' "$fix/main/$MEM/MEMORY.md" | sort | uniq -d)"
check_eq "t15: worktree is clean" "" "$(git -C "$fix/main" status --porcelain)"

# Test 16: arguments. One argument, or an option-like one, is a usage error;
# a ref the remote lacks fails before anything is touched.
fix="$(ref_fixture t16)"
echo "the note" > "$fix/main/$MEM/n.md"
before="$(git -C "$fix/main" rev-parse HEAD)"
check "t16: one argument is refused" test "$(run_in "$fix/main" "$SCRIPT" origin >/dev/null 2>&1; echo $?)" -ne 0
check "t16: an option-like ref is refused" test "$(run_in "$fix/main" "$SCRIPT" origin --all >/dev/null 2>&1; echo $?)" -ne 0
out="$(run_in "$fix/main" "$SCRIPT" origin integrate/missing 2>&1)" && rc=0 || rc=$?
check "t16: a missing ref exits non-zero" test "$rc" -ne 0
check "t16: names the ref it could not fetch" grep -q "integrate/missing" <<<"$out"
check_eq "t16: HEAD unchanged" "$before" "$(git -C "$fix/main" rev-parse HEAD)"
check_eq "t16: untracked note untouched" "the note" "$(cat "$fix/main/$MEM/n.md")"

# Test 17: the integration worktree is a linked worktree holding a copy of a
# main note that differs from what the merged phase PR commits (here a later
# local edit). The ref form syncs that copy back to main first (main ends
# with the edit), sets it aside, and fast-forwards. With the sync lock held
# it changes nothing; with no differing copy it never takes the lock. In a
# plain checkout (t17b) a differing copy may be the only one, so it still
# blocks the pull.
# int_fixture <name>: new_fixture with $REF checked out in a linked worktree
# $fix/main/.claude/worktrees/feat, no upstream (orchestrate's layout).
int_fixture() {
  local fix
  fix="$(new_fixture "$@")"
  git -C "$fix/main" push -q origin "main:$REF" 2>/dev/null
  git -C "$fix/main" fetch -q origin
  git -C "$fix/main" worktree add -q --no-track -b "$REF" "$fix/main/.claude/worktrees/feat" "origin/$REF"
  git -C "$fix/other" fetch -q origin
  git -C "$fix/other" switch -q --no-track -c "$REF" "origin/$REF"
  echo "$fix"
}
fix="$(int_fixture t17 union)"
INT="$fix/main/.claude/worktrees/feat"
echo "seeded" > "$fix/main/$MEM/s.md"
touch -t 202001010000 "$fix/main/$MEM/s.md"
echo "edited in the integration worktree" > "$INT/$MEM/s.md"
ref_commit "$fix" "- [s](s.md)" s.md "the phase PR's version"
before="$(git -C "$INT" rev-parse HEAD)"
mkdir "$fix/main/.claude/agent-memory/.sync.lock.d"
out="$(AGENT_MEMORY_LOCK_TRIES=1 run_in "$INT" "$SCRIPT" origin "$REF" 2>&1)" && rc=0 || rc=$?
check "t17: a held sync lock exits non-zero" test "$rc" -ne 0
check_eq "t17: ... with HEAD unchanged" "$before" "$(git -C "$INT" rev-parse HEAD)"
check_eq "t17: ... and the differing copy in place" "edited in the integration worktree" "$(cat "$INT/$MEM/s.md" 2>/dev/null || true)"
rmdir "$fix/main/.claude/agent-memory/.sync.lock.d"
out="$(run_in "$INT" "$SCRIPT" origin "$REF" 2>&1)" && rc=0 || rc=$?
check_eq "t17: exits 0" "0" "$rc"
check_eq "t17: at origin's $REF tip" "$(git -C "$fix/origin.git" rev-parse "$REF")" "$(git -C "$INT" rev-parse HEAD)"
check "t17: reports the differing copy set aside" grep -q "REMOVED untracked .*s.md (differs" <<<"$out"
check_eq "t17: worktree is clean" "" "$(git -C "$INT" status --porcelain)"
check_eq "t17: main got the edit first" "edited in the integration worktree" "$(cat "$fix/main/$MEM/s.md")"
# t17d: main's copy is the newer one, so the sync leaves it alone and the
# integration copy is the only one with its content: the pull lands, and
# the set-aside copy is kept and named rather than deleted.
fix="$(int_fixture t17d union)"
INT="$fix/main/.claude/worktrees/feat"
echo "integration edit" > "$INT/$MEM/s.md"
touch -t 202001010000 "$INT/$MEM/s.md"
echo "main edit" > "$fix/main/$MEM/s.md"
ref_commit "$fix" "- [s](s.md)" s.md "the phase PR's version"
out="$(run_in "$INT" "$SCRIPT" origin "$REF" 2>&1)" && rc=0 || rc=$?
check_eq "t17d: exits 0" "0" "$rc"
check "t17d: reports the kept set-aside" grep -q "KEPT set-aside notes in" <<<"$out"
aside="$(aside_dir "$fix/main/.git")"
check_eq "t17d: integration copy kept in the common git dir" "integration edit" "$(cat "$aside/$MEM/s.md" 2>/dev/null || true)"
git -C "$fix/main" worktree remove --force "$INT"
check_eq "t17d: ... which survives removing the worktree" "integration edit" "$(cat "$aside/$MEM/s.md" 2>/dev/null || true)"
check_eq "t17d: main's copy untouched" "main edit" "$(cat "$fix/main/$MEM/s.md")"
# t17e: the bare form in a linked worktree whose branch tracks main syncs a
# differing copy to main first, like the ref form, then sets it aside.
fix="$(new_fixture t17e union)"
git -C "$fix/main" worktree add -q --track -b feat "$fix/main/.claude/worktrees/feat" origin/main
WT="$fix/main/.claude/worktrees/feat"
upstream_commit "$fix" "- [s](s.md)" s.md "the PR's version"
echo "worktree draft" > "$WT/$MEM/s.md"
out="$(run_in "$WT" "$SCRIPT" 2>&1)" && rc=0 || rc=$?
check_eq "t17e: exits 0" "0" "$rc"
check_eq "t17e: at origin's main tip" "$(git -C "$fix/origin.git" rev-parse main)" "$(git -C "$WT" rev-parse HEAD)"
check "t17e: reports the sync" grep -q "REMOVED untracked .*s.md (differs from the incoming copy; synced" <<<"$out"
check_eq "t17e: main got the draft first" "worktree draft" "$(cat "$fix/main/$MEM/s.md")"
check_eq "t17e: nothing kept" "" "$(aside_dir "$fix/main/.git")"
fix="$(int_fixture t17c union)"
INT="$fix/main/.claude/worktrees/feat"
ref_commit "$fix" "- [up](up.md)"
echo "- [local](local.md)" >> "$INT/$MEM/MEMORY.md"
mkdir "$fix/main/.claude/agent-memory/.sync.lock.d"
out="$(AGENT_MEMORY_LOCK_TRIES=1 run_in "$INT" "$SCRIPT" origin "$REF" 2>&1)" && rc=0 || rc=$?
check_eq "t17c: no differing copy: a held lock doesn't matter" "0" "$rc"
check "t17c: dirty index kept" grep -qxF -- "- [local](local.md)" "$INT/$MEM/MEMORY.md"
rmdir "$fix/main/.claude/agent-memory/.sync.lock.d"
out="$(run_in "$INT" "$SCRIPT" origin "$REF" 2>&1)" && rc=0 || rc=$?
check_eq "t17c: nothing incoming, dirty index: exits 0" "0" "$rc"
check "t17c: ... and the index edit survives" grep -qxF -- "- [local](local.md)" "$INT/$MEM/MEMORY.md"
fix="$(ref_fixture t17b)"
ref_commit "$fix" "- [s](s.md)" s.md "edited by a task"
echo "seeded" > "$fix/main/$MEM/s.md"
out="$(run_in "$fix/main" "$SCRIPT" origin "$REF" 2>&1)" && rc=0 || rc=$?
check_eq "t17b: a plain checkout's differing copy doesn't block the pull" "0" "$rc"
check_eq "t17b: at origin's $REF tip" "$(git -C "$fix/origin.git" rev-parse "$REF")" "$(git -C "$fix/main" rev-parse HEAD)"
aside="$(aside_dir "$fix/main/.git")"
check_eq "t17b: the copy is kept, set aside" "seeded" "$(cat "$aside/$MEM/s.md" 2>/dev/null || true)"
check "t17b: reports it kept" grep -q "KEPT set-aside notes in" <<<"$out"

echo ""
echo "Passed: $pass, Failed: $fail"
[[ "$fail" -eq 0 ]]
