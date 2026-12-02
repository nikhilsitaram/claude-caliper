#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$REPO_ROOT/bin/seed-agent-memory"

pass=0
fail=0
TMPDIR_BASE="$(mktemp -d)"
trap 'chmod -R u+w "$TMPDIR_BASE" 2>/dev/null; rm -rf "$TMPDIR_BASE"' EXIT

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
    echo "FAIL: $desc (expected=$expected actual=$actual)"; fail=$((fail + 1))
  fi
}

# Fresh main repo + nested worktree fixture (pwd -P canonicalized so macOS's
# /var -> /private/var symlink doesn't trip path-equality assertions).
new_fixture() {
  local raw="$TMPDIR_BASE/$1"
  mkdir -p "$raw"
  local fix
  fix="$(cd "$raw" && pwd -P)"
  git -C "$fix" init -q -b main
  git -C "$fix" config user.email "test@example.com"
  git -C "$fix" config user.name "test"
  (cd "$fix" && touch .gitignore && git add .gitignore && git -c commit.gpgsign=false commit -qm "init")
  git -C "$fix" worktree add -q "$fix/wt" -b wt-branch
  echo "$fix"
}

# A repo that commits its agent memory. Callers add the worktree after the
# commit, so its checkout holds HEAD's tracked copies with fresh mtimes.
new_tracked_fixture() {
  local raw="$TMPDIR_BASE/$1"
  mkdir -p "$raw/.claude/agent-memory/agent-x"
  local fix
  fix="$(cd "$raw" && pwd -P)"
  git -C "$fix" init -q -b main
  git -C "$fix" config user.email "test@example.com"
  git -C "$fix" config user.name "test"
  printf '# Index\n- [x](x.md)\n' > "$fix/.claude/agent-memory/agent-x/MEMORY.md"
  echo "v1" > "$fix/.claude/agent-memory/agent-x/x.md"
  git -C "$fix" add .claude
  git -C "$fix" -c commit.gpgsign=false commit -qm "track memory"
  echo "$fix"
}

# Seed a memory file into the main repo before seeding the worktree.
seed_main() {
  mkdir -p "$1/.claude/agent-memory/agent-x"
  echo "prior memory" > "$1/.claude/agent-memory/agent-x/prior.md"
  printf '# Memory Index\n\n- [Prior](prior.md) — hook\n' > "$1/.claude/agent-memory/agent-x/MEMORY.md"
}

# Test 1: creates a REAL dir (not a symlink) at the worktree
fix="$(new_fixture t1)"
seed_main "$fix"
"$SCRIPT" "$fix/wt"
check "t1: worktree agent-memory is a real dir" test -d "$fix/wt/.claude/agent-memory"
check "t1: worktree agent-memory is NOT a symlink" test ! -L "$fix/wt/.claude/agent-memory"

# Test 2: copies main's memory into the worktree
fix="$(new_fixture t2)"
seed_main "$fix"
"$SCRIPT" "$fix/wt"
check "t2: prior memory file copied into worktree" test -f "$fix/wt/.claude/agent-memory/agent-x/prior.md"
content="$(cat "$fix/wt/.claude/agent-memory/agent-x/prior.md" 2>/dev/null || true)"
check_eq "t2: copied content matches" "prior memory" "$content"

# Test 3: a write into the seeded (real) dir succeeds and stays local
fix="$(new_fixture t3)"
seed_main "$fix"
"$SCRIPT" "$fix/wt"
echo "new" > "$fix/wt/.claude/agent-memory/agent-x/new.md"
check "t3: write into seeded dir lands in worktree" test -f "$fix/wt/.claude/agent-memory/agent-x/new.md"
check "t3: write did NOT leak into main repo" test ! -f "$fix/.claude/agent-memory/agent-x/new.md"

# Test 4: replaces a stale symlink (left by the old link-agent-memory) with a real dir
fix="$(new_fixture t4)"
seed_main "$fix"
mkdir -p "$fix/wt/.claude"
ln -s "$fix/.claude/agent-memory" "$fix/wt/.claude/agent-memory"
"$SCRIPT" "$fix/wt"
check "t4: stale symlink replaced by real dir" test ! -L "$fix/wt/.claude/agent-memory"
check "t4: real dir present after replacement" test -d "$fix/wt/.claude/agent-memory"

# Test 5: no-op when run against the main repo (no self-symlink, no error)
fix="$(new_fixture t5)"
seed_main "$fix"
"$SCRIPT" "$fix"
check "t5: main repo agent-memory not a symlink" test ! -L "$fix/.claude/agent-memory"

# Test 6: idempotent — a second run is a no-op that keeps a real dir
fix="$(new_fixture t6)"
seed_main "$fix"
"$SCRIPT" "$fix/wt"
"$SCRIPT" "$fix/wt"
check "t6: still a real dir after re-run" test -d "$fix/wt/.claude/agent-memory"
check "t6: still not a symlink after re-run" test ! -L "$fix/wt/.claude/agent-memory"

# Test 7: main repo with no agent-memory yet — seed still yields a real dir
fix="$(new_fixture t7)"
"$SCRIPT" "$fix/wt"
check "t7: real dir created even when main has no memory" test -d "$fix/wt/.claude/agent-memory"

# Test 7b: re-seed does not clobber a newer worktree file (copy-if-newer), and the
# sync lock dir in main never leaks into the worktree.
fix="$(new_fixture t7b)"
seed_main "$fix"
"$SCRIPT" "$fix/wt"
echo "worktree edit" > "$fix/wt/.claude/agent-memory/agent-x/prior.md"
touch -t 202612310000 "$fix/wt/.claude/agent-memory/agent-x/prior.md"
mkdir -p "$fix/.claude/agent-memory/.sync.lock.d"   # simulate a stray lock in main
"$SCRIPT" "$fix/wt"
check_eq "t7b: newer worktree file survives re-seed" "worktree edit" "$(cat "$fix/wt/.claude/agent-memory/agent-x/prior.md")"
check "t7b: sync lock dir not copied into worktree" test ! -e "$fix/wt/.claude/agent-memory/.sync.lock.d"

# Test 7c: seed never overwrites an existing worktree MEMORY.md, even when main's
# is newer (the sync-union asymmetry — seed must not clobber an un-synced index).
fix="$(new_fixture t7c)"
seed_main "$fix"
"$SCRIPT" "$fix/wt"
printf '# Memory Index\n\n- [Prior](prior.md) — hook\n- [WT only](wt.md) — added in worktree\n' > "$fix/wt/.claude/agent-memory/agent-x/MEMORY.md"
touch -t 202601010000 "$fix/wt/.claude/agent-memory/agent-x/MEMORY.md"
touch -t 202612310000 "$fix/.claude/agent-memory/agent-x/MEMORY.md"   # main's index is NEWER
"$SCRIPT" "$fix/wt"
check "t7c: worktree's un-synced index line survives re-seed" grep -q "WT only" "$fix/wt/.claude/agent-memory/agent-x/MEMORY.md"

# Layouts whose git dir isn't <main>/.git: a submodule (git dir under the
# superproject's .git/modules/) and a --separate-git-dir repo.
sub_fixture() {
  local base="$TMPDIR_BASE/$1"
  mkdir -p "$base"
  base="$(cd "$base" && pwd -P)"
  git -C "$base" init -q subsrc
  git -C "$base/subsrc" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m init
  git -C "$base" init -q super
  git -C "$base/super" -c protocol.file.allow=always submodule -q add "$base/subsrc" sub
  git -C "$base/super/sub" worktree add -q "$base/sub-wt" -b w
  echo "$base"
}

# Test 9: a submodule's linked worktree is seeded from the submodule checkout,
# and no .claude/ is created inside its git dir.
base="$(sub_fixture t9)"
seed_main "$base/super/sub"
"$SCRIPT" "$base/sub-wt"
check "t9: submodule checkout's memory copied into worktree" test -f "$base/sub-wt/.claude/agent-memory/agent-x/prior.md"
check "t9: nothing created inside the submodule's git dir" test ! -e "$base/super/.git/modules/sub/.claude"

# Test 9b: the submodule checkout itself is the main checkout — a no-op.
"$SCRIPT" "$base/super/sub"
check "t9b: submodule main checkout is a no-op" test ! -e "$base/super/.git/modules/sub/.claude"

# Test 10: a --separate-git-dir main checkout is a no-op too.
sep="$TMPDIR_BASE/t10/sep"
git init -q --separate-git-dir "$TMPDIR_BASE/t10/sep.gitdir" "$sep"
seed_main "$sep"
"$SCRIPT" "$sep"
check "t10: separate-git-dir main checkout is a no-op" test ! -e "$TMPDIR_BASE/t10/sep.gitdir/.claude"

# Test 8: errors when invoked without the required argument
if "$SCRIPT" >/dev/null 2>&1; then
  echo "FAIL: t8: should error when invoked without arg"; fail=$((fail + 1))
else
  echo "PASS: t8: errors without arg"; pass=$((pass + 1))
fi

# Test 11: a main file git lists as unmerged (an autostash pop that
# conflicted, issue #354) is not seeded, so its markers can't spread; the rest
# still is, including a note that merely quotes conflict markers.
fix="$(new_fixture t11)"
seed_main "$fix"
git -C "$fix" add .claude/agent-memory/agent-x/MEMORY.md
git -C "$fix" -c commit.gpgsign=false commit -qm "track index"
git -C "$fix" checkout -q -b side
echo "- [side](side.md)" >> "$fix/.claude/agent-memory/agent-x/MEMORY.md"
git -C "$fix" -c commit.gpgsign=false commit -qam "side"
git -C "$fix" checkout -q main
echo "- [main](main.md)" >> "$fix/.claude/agent-memory/agent-x/MEMORY.md"
git -C "$fix" -c commit.gpgsign=false commit -qam "main"
git -C "$fix" merge -q side >/dev/null 2>&1 || true
printf 'Gotcha: a conflict looks like\n<<<<<<< ours\na\n=======\nb\n>>>>>>> theirs\n' > "$fix/.claude/agent-memory/agent-x/quoted.md"
check "t11: precondition: main's index is unmerged" test -n "$(git -C "$fix" ls-files -u)"
err="$("$SCRIPT" "$fix/wt" 2>&1)" && rc=0 || rc=$?
check_eq "t11: still exits 0" "0" "$rc"
check "t11: conflicted MEMORY.md not seeded" test ! -e "$fix/wt/.claude/agent-memory/agent-x/MEMORY.md"
check "t11: warns, naming the file" grep -q "agent-x/MEMORY.md" <<<"$err"
check "t11: other memory still seeded" test -f "$fix/wt/.claude/agent-memory/agent-x/prior.md"
check "t11: note quoting conflict markers still seeded" test -f "$fix/wt/.claude/agent-memory/agent-x/quoted.md"

# Test tr1 (tracked memory): seed leaves the worktree's tracked files at HEAD
# even when main holds a newer uncommitted edit, so a fresh worktree starts
# clean; a note main has but doesn't track is still seeded.
fix="$(new_tracked_fixture tr1)"
git -C "$fix" worktree add -q "$fix/wt" -b wt
sleep 1
echo "v2 uncommitted in main" > "$fix/.claude/agent-memory/agent-x/x.md"
echo "untracked in main" > "$fix/.claude/agent-memory/agent-x/extra.md"
"$SCRIPT" "$fix/wt"
check_eq "tr1: tracked note stays at HEAD" "v1" "$(cat "$fix/wt/.claude/agent-memory/agent-x/x.md")"
check_eq "tr1: tracked files clean" "" "$(git -C "$fix/wt" status --porcelain --untracked-files=no)"
check_eq "tr1: untracked main note still seeded" "untracked in main" "$(cat "$fix/wt/.claude/agent-memory/agent-x/extra.md" 2>/dev/null || true)"

# Test tr2 (tracked memory): a tracked note with a non-ASCII name (which git
# quotes unless asked for NUL-delimited output) is left at HEAD too.
fix="$(new_tracked_fixture tr2)"
echo "v1" > "$fix/.claude/agent-memory/agent-x/café.md"
git -C "$fix" add .claude
git -C "$fix" -c commit.gpgsign=false commit -qm "accented note"
git -C "$fix" worktree add -q "$fix/wt" -b wt
sleep 1
echo "v2 uncommitted in main" > "$fix/.claude/agent-memory/agent-x/café.md"
"$SCRIPT" "$fix/wt"
check_eq "tr2: non-ASCII tracked note stays at HEAD" "v1" "$(cat "$fix/wt/.claude/agent-memory/agent-x/café.md")"
check_eq "tr2: tracked files clean" "" "$(git -C "$fix/wt" status --porcelain --untracked-files=no)"

echo "---"
echo "Passed: $pass, Failed: $fail"
[[ "$fail" -eq 0 ]]
