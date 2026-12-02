#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$REPO_ROOT/bin/sync-agent-memory"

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
    echo "FAIL: $desc (expected=[$expected] actual=[$actual])"; fail=$((fail + 1))
  fi
}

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

# Test 1: individual memory files written in the worktree are copied into main
fix="$(new_fixture t1)"
mkdir -p "$fix/wt/.claude/agent-memory/agent-x"
echo "learned" > "$fix/wt/.claude/agent-memory/agent-x/learned.md"
"$SCRIPT" "$fix/wt"
check "t1: worktree memory file copied to main" test -f "$fix/.claude/agent-memory/agent-x/learned.md"
check_eq "t1: content preserved" "learned" "$(cat "$fix/.claude/agent-memory/agent-x/learned.md" 2>/dev/null || true)"

# Test 2: MEMORY.md is union-merged — main's entry AND the worktree's entry survive,
# with a single header line.
fix="$(new_fixture t2)"
mkdir -p "$fix/.claude/agent-memory/agent-x" "$fix/wt/.claude/agent-memory/agent-x"
printf '# Memory Index\n\n- [Main entry](main.md) — from main\n' > "$fix/.claude/agent-memory/agent-x/MEMORY.md"
printf '# Memory Index\n\n- [WT entry](wt.md) — from worktree\n' > "$fix/wt/.claude/agent-memory/agent-x/MEMORY.md"
"$SCRIPT" "$fix/wt"
merged="$fix/.claude/agent-memory/agent-x/MEMORY.md"
check "t2: main entry retained in merged MEMORY.md" grep -q "Main entry" "$merged"
check "t2: worktree entry added to merged MEMORY.md" grep -q "WT entry" "$merged"
header_count="$(grep -c '^# Memory Index$' "$merged" 2>/dev/null || echo 0)"
check_eq "t2: single header after union-merge" "1" "$header_count"

# Test 2b: an UNCHANGED multi-blank index survives a sync byte-identical — no
# rewrite, no blank-separator collapse (regression the smoke test caught).
fix="$(new_fixture t2b)"
mkdir -p "$fix/.claude/agent-memory/agent-x" "$fix/wt/.claude/agent-memory/agent-x"
printf '# Memory Index\n\n- [One](one.md) — a\n\n- [Two](two.md) — b\n' > "$fix/.claude/agent-memory/agent-x/MEMORY.md"
cp "$fix/.claude/agent-memory/agent-x/MEMORY.md" "$fix/wt/.claude/agent-memory/agent-x/MEMORY.md"
before="$(cat "$fix/.claude/agent-memory/agent-x/MEMORY.md")"
"$SCRIPT" "$fix/wt"
after="$(cat "$fix/.claude/agent-memory/agent-x/MEMORY.md")"
check_eq "t2b: unchanged index left byte-identical (blanks preserved)" "$before" "$after"

# Test 2c: a new worktree entry is appended while main's blank separators survive.
fix="$(new_fixture t2c)"
mkdir -p "$fix/.claude/agent-memory/agent-x" "$fix/wt/.claude/agent-memory/agent-x"
printf '# Memory Index\n\n- [One](one.md) — a\n\n- [Two](two.md) — b\n' > "$fix/.claude/agent-memory/agent-x/MEMORY.md"
printf '# Memory Index\n\n- [One](one.md) — a\n\n- [Two](two.md) — b\n- [Three](three.md) — c\n' > "$fix/wt/.claude/agent-memory/agent-x/MEMORY.md"
"$SCRIPT" "$fix/wt"
merged="$fix/.claude/agent-memory/agent-x/MEMORY.md"
check "t2c: pre-existing entries retained" grep -q "One](one.md)" "$merged"
check "t2c: new entry appended" grep -q "Three](three.md)" "$merged"
blank_count="$(grep -c '^$' "$merged" 2>/dev/null || echo 0)"
check_eq "t2c: blank separators preserved (2 blanks, not collapsed)" "2" "$blank_count"

# Test 2d: main's MEMORY.md lacks a trailing newline — a new worktree entry must
# land on its own line, not glued onto main's last line.
fix="$(new_fixture t2d)"
mkdir -p "$fix/.claude/agent-memory/agent-x" "$fix/wt/.claude/agent-memory/agent-x"
printf '# Memory Index\n\n- [One](one.md) — a' > "$fix/.claude/agent-memory/agent-x/MEMORY.md"   # NO trailing newline
printf '# Memory Index\n\n- [One](one.md) — a\n- [Two](two.md) — b\n' > "$fix/wt/.claude/agent-memory/agent-x/MEMORY.md"
"$SCRIPT" "$fix/wt"
merged="$fix/.claude/agent-memory/agent-x/MEMORY.md"
check "t2d: new entry present" grep -q "Two](two.md)" "$merged"
glued="$(grep -c 'a- \[Two' "$merged" 2>/dev/null || true)"   # grep -c prints 0 and exits 1 on no match
check_eq "t2d: entries not glued onto main's last line" "0" "$glued"

# Test 2e: a line duplicated within the worktree index is appended at most once.
fix="$(new_fixture t2e)"
mkdir -p "$fix/.claude/agent-memory/agent-x" "$fix/wt/.claude/agent-memory/agent-x"
printf '# Memory Index\n\n- [One](one.md) — a\n' > "$fix/.claude/agent-memory/agent-x/MEMORY.md"
printf '# Memory Index\n\n- [One](one.md) — a\n- [Dup](dup.md) — d\n- [Dup](dup.md) — d\n' > "$fix/wt/.claude/agent-memory/agent-x/MEMORY.md"
"$SCRIPT" "$fix/wt"
dup_count="$(grep -c 'Dup](dup.md)' "$fix/.claude/agent-memory/agent-x/MEMORY.md" 2>/dev/null || echo 0)"
check_eq "t2e: duplicated worktree line appended once" "1" "$dup_count"

# Test 2g: a lock left by a crashed holder (>30s old) is stolen and the sync
# goes through, on GNU stat (Linux) as well as BSD stat (macOS).
fix="$(new_fixture t2g)"
mkdir -p "$fix/.claude/agent-memory/.sync.lock.d" "$fix/wt/.claude/agent-memory/agent-x"
touch -t 202001010000 "$fix/.claude/agent-memory/.sync.lock.d"
echo "after steal" > "$fix/wt/.claude/agent-memory/agent-x/stolen.md"
if AGENT_MEMORY_LOCK_TRIES=3 "$SCRIPT" "$fix/wt" 2>/dev/null; then
  echo "PASS: t2g: stale lock stolen, sync succeeds"; pass=$((pass + 1))
else
  echo "FAIL: t2g: stale lock stolen, sync succeeds"; fail=$((fail + 1))
fi
check_eq "t2g: memory merged after the steal" "after steal" "$(cat "$fix/.claude/agent-memory/agent-x/stolen.md" 2>/dev/null || true)"

# Test 2f: lock held by a fresh (non-stale) holder -> sync skips (fail-closed),
# leaving the worktree's memory unmerged rather than racing the merge.
fix="$(new_fixture t2f)"
mkdir -p "$fix/.claude/agent-memory" "$fix/wt/.claude/agent-memory/agent-x"
echo "unmerged" > "$fix/wt/.claude/agent-memory/agent-x/held.md"
mkdir "$fix/.claude/agent-memory/.sync.lock.d"   # simulate a live holder
if AGENT_MEMORY_LOCK_TRIES=2 "$SCRIPT" "$fix/wt" 2>/dev/null; then
  echo "FAIL: t2f: skip exits non-zero (nothing persisted)"; fail=$((fail + 1))
else
  echo "PASS: t2f: skip exits non-zero (nothing persisted)"; pass=$((pass + 1))
fi
check "t2f: fail-closed — did not merge while lock held" test ! -f "$fix/.claude/agent-memory/agent-x/held.md"
rmdir "$fix/.claude/agent-memory/.sync.lock.d" 2>/dev/null || true

# Test 3: copy-if-newer — a main file NEWER than the worktree's copy is not clobbered
fix="$(new_fixture t3)"
mkdir -p "$fix/.claude/agent-memory/agent-x" "$fix/wt/.claude/agent-memory/agent-x"
echo "old worktree" > "$fix/wt/.claude/agent-memory/agent-x/shared.md"
touch -t 202601010000 "$fix/wt/.claude/agent-memory/agent-x/shared.md"
echo "newer main" > "$fix/.claude/agent-memory/agent-x/shared.md"
touch -t 202612310000 "$fix/.claude/agent-memory/agent-x/shared.md"
"$SCRIPT" "$fix/wt"
check_eq "t3: newer main file not clobbered by older worktree file" "newer main" "$(cat "$fix/.claude/agent-memory/agent-x/shared.md")"

# Test 3b: copy-if-newer — a worktree file NEWER than main's copy DOES update main
fix="$(new_fixture t3b)"
mkdir -p "$fix/.claude/agent-memory/agent-x" "$fix/wt/.claude/agent-memory/agent-x"
echo "old main" > "$fix/.claude/agent-memory/agent-x/shared.md"
touch -t 202601010000 "$fix/.claude/agent-memory/agent-x/shared.md"
echo "newer worktree" > "$fix/wt/.claude/agent-memory/agent-x/shared.md"
touch -t 202612310000 "$fix/wt/.claude/agent-memory/agent-x/shared.md"
"$SCRIPT" "$fix/wt"
check_eq "t3b: newer worktree file updates main" "newer worktree" "$(cat "$fix/.claude/agent-memory/agent-x/shared.md")"

# Test 4: memory survives `git worktree remove` after a sync
fix="$(new_fixture t4)"
mkdir -p "$fix/wt/.claude/agent-memory/agent-x"
echo "persistent" > "$fix/wt/.claude/agent-memory/agent-x/persistent.md"
"$SCRIPT" "$fix/wt"
# The real cleanup path: clear caliper's scratch, then a bare remove.
"$REPO_ROOT/bin/clear-worktree-scratch" "$fix/wt"
git -C "$fix" worktree remove "$fix/wt" >/dev/null
check "t4: worktree removed" test ! -e "$fix/wt"
check "t4: synced memory survives worktree removal" test -f "$fix/.claude/agent-memory/agent-x/persistent.md"

# Test 5: no-op when run against the main repo
fix="$(new_fixture t5)"
mkdir -p "$fix/.claude/agent-memory/agent-x"
echo "main only" > "$fix/.claude/agent-memory/agent-x/m.md"
"$SCRIPT" "$fix"
check "t5: main repo run leaves file intact" test -f "$fix/.claude/agent-memory/agent-x/m.md"

# Test 6: worktree agent-memory is a symlink (old broken state) — skip gracefully
fix="$(new_fixture t6)"
mkdir -p "$fix/.claude/agent-memory" "$fix/wt/.claude"
ln -s "$fix/.claude/agent-memory" "$fix/wt/.claude/agent-memory"
if "$SCRIPT" "$fix/wt" >/dev/null 2>&1; then
  echo "PASS: t6: symlinked worktree memory skipped without error"; pass=$((pass + 1))
else
  echo "FAIL: t6: errored on symlinked worktree memory"; fail=$((fail + 1))
fi

# Test 7: worktree has no agent-memory dir — no-op, no error
fix="$(new_fixture t7)"
if "$SCRIPT" "$fix/wt" >/dev/null 2>&1; then
  echo "PASS: t7: no-op when worktree has no memory"; pass=$((pass + 1))
else
  echo "FAIL: t7: errored when worktree has no memory"; fail=$((fail + 1))
fi

# Test 8: two worktrees syncing sequentially both persist (additive merge)
fix="$(new_fixture t8)"
git -C "$fix" worktree add -q "$fix/wt2" -b wt2-branch
mkdir -p "$fix/wt/.claude/agent-memory/agent-x" "$fix/wt2/.claude/agent-memory/agent-x"
echo "from wt1" > "$fix/wt/.claude/agent-memory/agent-x/wt1.md"
echo "from wt2" > "$fix/wt2/.claude/agent-memory/agent-x/wt2.md"
"$SCRIPT" "$fix/wt"
"$SCRIPT" "$fix/wt2"
check "t8: first worktree's memory persisted" test -f "$fix/.claude/agent-memory/agent-x/wt1.md"
check "t8: second worktree's memory persisted" test -f "$fix/.claude/agent-memory/agent-x/wt2.md"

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

# Test 10: a submodule's linked worktree syncs into the submodule checkout, not
# into a .claude/ inside its git dir.
base="$(sub_fixture t10)"
mkdir -p "$base/sub-wt/.claude/agent-memory/agent-x"
echo "learned" > "$base/sub-wt/.claude/agent-memory/agent-x/new.md"
"$SCRIPT" "$base/sub-wt"
check_eq "t10: synced into the submodule checkout" "learned" "$(cat "$base/super/sub/.claude/agent-memory/agent-x/new.md" 2>/dev/null || true)"
check "t10: nothing written inside the submodule's git dir" test ! -e "$base/super/.git/modules/sub/.claude"

# Test 10b: the submodule checkout itself is the main checkout — a no-op.
mkdir -p "$base/super/sub/.claude/agent-memory/agent-y"
echo "main" > "$base/super/sub/.claude/agent-memory/agent-y/own.md"
"$SCRIPT" "$base/super/sub"
check "t10b: submodule main checkout is a no-op" test ! -e "$base/super/.git/modules/sub/.claude"

# Test 11: a --separate-git-dir main checkout is a no-op too.
sep="$TMPDIR_BASE/t11/sep"
git init -q --separate-git-dir "$TMPDIR_BASE/t11/sep.gitdir" "$sep"
mkdir -p "$sep/.claude/agent-memory/agent-x"
echo "main" > "$sep/.claude/agent-memory/agent-x/own.md"
"$SCRIPT" "$sep"
check "t11: separate-git-dir main checkout is a no-op" test ! -e "$TMPDIR_BASE/t11/sep.gitdir/.claude"

# Test 9: errors without the required argument
if "$SCRIPT" >/dev/null 2>&1; then
  echo "FAIL: t9: should error when invoked without arg"; fail=$((fail + 1))
else
  echo "PASS: t9: errors without arg"; pass=$((pass + 1))
fi

# Test tr1 (tracked memory): main's uncommitted edit to a tracked note, made
# before the worktree existed, survives seed + sync of an untouched worktree
# (its checkout copy is newer by mtime but carries nothing new).
fix="$(new_tracked_fixture tr1)"
sleep 1
echo "v2 uncommitted in main" > "$fix/.claude/agent-memory/agent-x/x.md"
sleep 1
git -C "$fix" worktree add -q "$fix/wt" -b wt
"$REPO_ROOT/bin/seed-agent-memory" "$fix/wt"
"$SCRIPT" "$fix/wt"
check_eq "tr1: main's uncommitted edit survives" "v2 uncommitted in main" "$(cat "$fix/.claude/agent-memory/agent-x/x.md")"

# Test tr2 (tracked memory): a tracked note the worktree changed, and a new
# untracked one, still sync to main; an unchanged tracked index adds nothing.
fix="$(new_tracked_fixture tr2)"
git -C "$fix" worktree add -q "$fix/wt" -b wt
printf '# Index\n' > "$fix/.claude/agent-memory/agent-x/MEMORY.md"
sleep 1
echo "v2 from the worktree" > "$fix/wt/.claude/agent-memory/agent-x/x.md"
echo "new" > "$fix/wt/.claude/agent-memory/agent-x/new.md"
"$SCRIPT" "$fix/wt"
check_eq "tr2: changed tracked note synced" "v2 from the worktree" "$(cat "$fix/.claude/agent-memory/agent-x/x.md")"
check_eq "tr2: new untracked note synced" "new" "$(cat "$fix/.claude/agent-memory/agent-x/new.md" 2>/dev/null || true)"
check_eq "tr2: unchanged index adds nothing" "# Index" "$(cat "$fix/.claude/agent-memory/agent-x/MEMORY.md")"

# Test tr3 (tracked memory): the tr1 guarantee holds for a non-ASCII name.
fix="$(new_tracked_fixture tr3)"
echo "v1" > "$fix/.claude/agent-memory/agent-x/café.md"
git -C "$fix" add .claude
git -C "$fix" -c commit.gpgsign=false commit -qm "accented note"
sleep 1
echo "v2 uncommitted in main" > "$fix/.claude/agent-memory/agent-x/café.md"
sleep 1
git -C "$fix" worktree add -q "$fix/wt" -b wt
"$SCRIPT" "$fix/wt"
check_eq "tr3: main's uncommitted edit survives (non-ASCII name)" "v2 uncommitted in main" "$(cat "$fix/.claude/agent-memory/agent-x/café.md")"

# Test tr4 (tracked memory): a main path git lists as unmerged (an autostash
# pop that conflicted) is left for the user, never overwritten or appended to.
fix="$(new_tracked_fixture tr4)"
git -C "$fix" checkout -q -b side
echo "side" > "$fix/.claude/agent-memory/agent-x/x.md"
git -C "$fix" -c commit.gpgsign=false commit -qam side
git -C "$fix" checkout -q main
echo "main" > "$fix/.claude/agent-memory/agent-x/x.md"
git -C "$fix" -c commit.gpgsign=false commit -qam main
git -C "$fix" merge -q side >/dev/null 2>&1 || true
check "tr4: precondition: x.md is unmerged" test -n "$(git -C "$fix" ls-files -u)"
before="$(cat "$fix/.claude/agent-memory/agent-x/x.md")"
git -C "$fix" worktree add -q "$fix/wt" -b wt side 2>/dev/null
sleep 1
echo "newer from the worktree" > "$fix/wt/.claude/agent-memory/agent-x/x.md"
err="$("$SCRIPT" "$fix/wt" 2>&1)" && rc=0 || rc=$?
check "tr4: exits non-zero, so clear keeps the worktree copy" test "$rc" -ne 0
check_eq "tr4: conflicted main note untouched" "$before" "$(cat "$fix/.claude/agent-memory/agent-x/x.md")"
check "tr4: warns, naming the file" grep -q "agent-x/x.md" <<<"$err"

# Test t2h: an empty main index still receives the worktree's new lines (an
# empty first input must not make the merge read the worktree file as main's).
fix="$(new_fixture t2h)"
mkdir -p "$fix/.claude/agent-memory/agent-x" "$fix/wt/.claude/agent-memory/agent-x"
: > "$fix/.claude/agent-memory/agent-x/MEMORY.md"
printf '# Index\n- [n](n.md)\n' > "$fix/wt/.claude/agent-memory/agent-x/MEMORY.md"
"$SCRIPT" "$fix/wt"
check "t2h: new line reaches an empty main index" grep -qxF -- "- [n](n.md)" "$fix/.claude/agent-memory/agent-x/MEMORY.md"

echo "---"
echo "Passed: $pass, Failed: $fail"
[[ "$fail" -eq 0 ]]
