#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$REPO_ROOT/bin/caliper-memory-index"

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

MEM=".claude/agent-memory/agent-x"

# --- keys -------------------------------------------------------------------
f="$TMPDIR_BASE/keys.md"
printf '%s\n' '# Index' '- [a](a.md) — hook (see [b](b.md))' '* [c](./c.md)' \
  '- [web](https://example.com/w.md)' '- [abs](/abs.md)' '- [anchor](#x.md)' \
  '- [txt](t.txt)' 'prose [d](d.md)' '  + [e](sub/e.md)' > "$f"
check_eq "keys: first relative .md link of each list item" \
  "$(printf 'a.md\nc.md\nsub/e.md')" "$("$SCRIPT" keys "$f")"

# --- normalize ----------------------------------------------------------------
# repo <name> <index lines...>: a main checkout tracking agent memory, with
# MEMORY.md merged by the union driver, as repos that commit memory set it.
repo() {
  local r="$TMPDIR_BASE/$1"; shift
  git init -q "$r"
  mkdir -p "$r/$MEM"
  echo '.claude/agent-memory/**/MEMORY.md merge=union' > "$r/.gitattributes"
  printf '%s\n' "$@" > "$r/$MEM/MEMORY.md"
  git -C "$r" add -A
  git -C "$r" commit -qm init
  echo "$r"
}
# edit <repo> <commit-subject> <sed-expr>: change the index and commit it.
edit() {
  sed -i.bak "$3" "$1/$MEM/MEMORY.md" && rm -f "$1/$MEM/MEMORY.md.bak"
  git -C "$1" commit -qam "$2"
}
append() {
  printf '%s\n' "$3" >> "$1/$MEM/MEMORY.md"
  git -C "$1" commit -qam "$2"
}
normalize() { (cd "$1" && "$SCRIPT" normalize "$2"); }
idx() { cat "$1/$MEM/MEMORY.md"; }

# N1: PR A rewords the last pointer; PR B, branched before A merged,
# appends after it. B's union rebase keeps both sides of the touching hunks.
r="$(repo n1 '# Index' '- [a](a.md) — v1')"
git -C "$r" checkout -qb B
append "$r" "B: index b" '- [b](b.md) — b'
git -C "$r" checkout -q main
edit "$r" "A: reword a" 's/v1/v2/'
git -C "$r" checkout -q B
git -C "$r" rebase -q main
check_eq "n1: precondition: the union rebase doubles a's pointer" \
  "$(printf '%s\n' '# Index' '- [a](a.md) — v2' '- [a](a.md) — v1' '- [b](b.md) — b')" "$(idx "$r")"
before="$(git -C "$r" rev-parse HEAD)"
out="$(normalize "$r" main 2>&1)" && rc=0 || rc=$?
check_eq "n1: exits 0" "0" "$rc"
check_eq "n1: one pointer for a, the base's reword; b kept" \
  "$(printf '%s\n' '# Index' '- [a](a.md) — v2' '- [b](b.md) — b')" "$(idx "$r")"
check_eq "n1: committed on top of the rebased branch" "$before" "$(git -C "$r" rev-parse HEAD~1)"
check_eq "n1: the commit holds only the index" "$MEM/MEMORY.md" "$(git -C "$r" show --name-only --format= HEAD)"
check_eq "n1: tree clean afterwards" "" "$(git -C "$r" status --porcelain)"
check "n1: names the index it normalized" grep -qF "$MEM/MEMORY.md" <<<"$out"
head1="$(git -C "$r" rev-parse HEAD)" bytes1="$(idx "$r")"
normalize "$r" main >/dev/null 2>&1 && rc=0 || rc=$?
check_eq "n1: a second run exits 0" "0" "$rc"
check_eq "n1: a second run commits nothing" "$head1" "$(git -C "$r" rev-parse HEAD)"
check_eq "n1: a second run leaves the index as it was" "$bytes1" "$(idx "$r")"

# N2: the mirror: the branch itself rewords a, and the base appended after
# it meanwhile. The branch's own line wins, not the base's.
r="$(repo n2 '# Index' '- [a](a.md) — v1')"
git -C "$r" checkout -qb B
edit "$r" "B: reword a" 's/v1/v3/'
git -C "$r" checkout -q main
append "$r" "C: index c" '- [c](c.md) — c'
git -C "$r" checkout -q B
git -C "$r" rebase -q main
check_eq "n2: precondition: a is indexed twice" "2" "$(grep -c '(a.md)' "$r/$MEM/MEMORY.md")"
normalize "$r" main >/dev/null
check_eq "n2: one pointer for a, the branch's reword" "- [a](a.md) — v3" "$(grep '(a.md)' "$r/$MEM/MEMORY.md")"
check_eq "n2: base's appended pointer kept" "1" "$(grep -cxF -- '- [c](c.md) — c' "$r/$MEM/MEMORY.md")"

# N3: lines without a key (headers, prose, URL pointers, separators, blank
# lines, repeated or not) keep their place; only the doubled key collapses,
# at its first line's position.
r="$(repo n3 '# Index' '' '- [a](a.md) — v1' '---' 'prose' '---' '' '- [w](https://x.test/w.md)' '- [w](https://x.test/w.md)')"
git -C "$r" checkout -qb B
edit "$r" "B: index b after a" '/(a.md)/a\
- [b](b.md) — b
'
git -C "$r" checkout -q main
edit "$r" "A: reword a" 's/v1/v2/'
git -C "$r" checkout -q B
git -C "$r" rebase -q main
check_eq "n3: precondition: a is indexed twice" "2" "$(grep -c '(a.md)' "$r/$MEM/MEMORY.md")"
normalize "$r" main >/dev/null
check_eq "n3: only the doubled key collapsed" \
  "$(printf '%s\n' '# Index' '' '- [a](a.md) — v2' '- [b](b.md) — b' '---' 'prose' '---' '' '- [w](https://x.test/w.md)' '- [w](https://x.test/w.md)')" \
  "$(idx "$r")"

# N4: an index already one pointer per note is byte-identical, mtime and
# all, and nothing is committed.
r="$(repo n4 '# Index' '- [a](a.md) — v1')"
git -C "$r" checkout -qb B
append "$r" "B: index b" '- [b](b.md) — b'
printf 'no trailing newline' >> "$r/$MEM/MEMORY.md"
git -C "$r" commit -qam "B: prose"
touch -t 202001010000 "$r/$MEM/MEMORY.md"
head0="$(git -C "$r" rev-parse HEAD)" sum0="$(cksum < "$r/$MEM/MEMORY.md")"
normalize "$r" main >/dev/null 2>&1 && rc=0 || rc=$?
check_eq "n4: exits 0" "0" "$rc"
check_eq "n4: nothing committed" "$head0" "$(git -C "$r" rev-parse HEAD)"
check_eq "n4: byte-identical" "$sum0" "$(cksum < "$r/$MEM/MEMORY.md")"
check "n4: not rewritten (mtime kept)" test ! "$r/$MEM/MEMORY.md" -nt "$r/.gitattributes"

# N5: a target the base tip itself indexes twice gives no single line to
# prefer: it's left alone.
r="$(repo n5 '# Index' '- [a](a.md) — v1' '- [a](a.md) — v0')"
git -C "$r" checkout -qb B
append "$r" "B: index b" '- [b](b.md) — b'
head0="$(git -C "$r" rev-parse HEAD)"
normalize "$r" main >/dev/null
check_eq "n5: base's own double left alone" "$head0" "$(git -C "$r" rev-parse HEAD)"

# N6: an index with uncommitted changes is skipped with a warning (the
# commit would sweep them in), and the run exits 3 so the caller doesn't
# push the double; committing the edits and rerunning collapses it.
r="$(repo n6 '# Index' '- [a](a.md) — v1')"
git -C "$r" checkout -qb B
append "$r" "B: index b" '- [b](b.md) — b'
git -C "$r" checkout -q main
edit "$r" "A: reword a" 's/v1/v2/'
git -C "$r" checkout -q B
git -C "$r" rebase -q main
echo '- [z](z.md)' >> "$r/$MEM/MEMORY.md"
head0="$(git -C "$r" rev-parse HEAD)"
out="$(normalize "$r" main 2>&1)" && rc=0 || rc=$?
check_eq "n6: exits 3" "3" "$rc"
check_eq "n6: nothing committed" "$head0" "$(git -C "$r" rev-parse HEAD)"
check "n6: warns about the dirty index" grep -q "WARN.*uncommitted" <<<"$out"
git -C "$r" commit -qam "B: index z"
normalize "$r" main >/dev/null 2>&1 && rc=0 || rc=$?
check_eq "n6: after committing the edit, a rerun exits 0 and collapses" "0 1" "$rc $(grep -c '(a.md)' "$r/$MEM/MEMORY.md")"

# N7: a repo that doesn't track its memory is left untouched.
r="$TMPDIR_BASE/n7"
git init -q "$r"
echo app > "$r/app.txt"
git -C "$r" add app.txt
git -C "$r" commit -qm init
mkdir -p "$r/$MEM"
printf '%s\n' '- [a](a.md) — v1' '- [a](a.md) — v2' > "$r/$MEM/MEMORY.md"
normalize "$r" main >/dev/null 2>&1 && rc=0 || rc=$?
check_eq "n7: untracked memory: exits 0" "0" "$rc"
check_eq "n7: untracked index untouched" "2" "$(grep -c '(a.md)' "$r/$MEM/MEMORY.md")"

# N8: a base ref that doesn't resolve is an error, not a silent no-op.
r="$(repo n8 '# Index')"
normalize "$r" no-such-ref >/dev/null 2>&1 && rc=0 || rc=$?
check "n8: unknown base exits non-zero" test "$rc" -ne 0

# N9: a rebase stopped on a conflict elsewhere, with the doubled index
# already replayed: normalize refuses, touching nothing, rather than
# committing onto a half-replayed branch.
r="$(repo n9 '# Index' '- [a](a.md) — v1')"
echo base > "$r/app.txt"
git -C "$r" add app.txt
git -C "$r" commit -qm app
git -C "$r" checkout -qb B
append "$r" "B: index b" '- [b](b.md) — b'
echo branch > "$r/app.txt"
git -C "$r" commit -qam "B: app"
git -C "$r" checkout -q main
edit "$r" "A: reword a" 's/v1/v2/'
echo main > "$r/app.txt"
git -C "$r" commit -qam "A: app"
git -C "$r" checkout -q B
git -C "$r" rebase -q main >/dev/null 2>&1 || true
check "n9: precondition: the rebase stopped" test -d "$r/.git/rebase-merge"
check_eq "n9: precondition: a is indexed twice" "2" "$(grep -c '(a.md)' "$r/$MEM/MEMORY.md")"
sum0="$(cksum < "$r/$MEM/MEMORY.md")"
out="$(normalize "$r" main 2>&1)" && rc=0 || rc=$?
check "n9: refuses mid-rebase" test "$rc" -ne 0
check "n9: says why" grep -q "in progress" <<<"$out"
check_eq "n9: index untouched" "$sum0" "$(cksum < "$r/$MEM/MEMORY.md")"

# N10: a refused commit (a pre-commit hook) exits non-zero and puts HEAD's
# index back, so the tree stays clean and a rerun can try again rather
# than skipping a dirty index and exiting 0.
r="$(repo n10 '# Index' '- [a](a.md) — v1')"
git -C "$r" checkout -qb B
append "$r" "B: index b" '- [b](b.md) — b'
git -C "$r" checkout -q main
edit "$r" "A: reword a" 's/v1/v2/'
git -C "$r" checkout -q B
git -C "$r" rebase -q main
printf '#!/bin/sh\nexit 1\n' > "$r/.git/hooks/pre-commit"
chmod +x "$r/.git/hooks/pre-commit"
head0="$(git -C "$r" rev-parse HEAD)"
out="$(normalize "$r" main 2>&1)" && rc=0 || rc=$?
check "n10: a refused commit exits non-zero" test "$rc" -ne 0
check_eq "n10: nothing committed" "$head0" "$(git -C "$r" rev-parse HEAD)"
check_eq "n10: HEAD's index put back (tree clean)" "" "$(git -C "$r" status --porcelain)"
rm -f "$r/.git/hooks/pre-commit"
normalize "$r" main >/dev/null 2>&1 && rc=0 || rc=$?
check_eq "n10: once the hook allows it, a rerun commits" "0 1" "$rc $(grep -c '(a.md)' "$r/$MEM/MEMORY.md")"
check_eq "n10: no temp file left behind" "" "$(find "$r/$MEM" -name '.sync.*')"

# --- winners ------------------------------------------------------------------
# The key's note beside <src> decides: absent from <dest>'s directory, listed
# as won, or listed as tied with <src> the newer index.
w="$TMPDIR_BASE/win" && mkdir -p "$w/src" "$w/dest"
printf '%s\n' '- [n](new.md)' '- [w](won.md)' '- [t](tied.md)' '- [l](lost.md)' > "$w/src/MEMORY.md"
cp "$w/src/MEMORY.md" "$w/dest/MEMORY.md"
touch "$w/dest/won.md" "$w/dest/tied.md" "$w/dest/lost.md"
printf '%s\n' "$w/src/won.md" > "$w/won" && printf '%s\n' "$w/src/tied.md" > "$w/tied"
touch -t 202001010000 "$w/dest/MEMORY.md"
check_eq "winners: absent, won, and tied with a newer index" "$(printf 'new.md\nwon.md\ntied.md')" \
  "$("$SCRIPT" winners "$w/src/MEMORY.md" "$w/dest/MEMORY.md" "$w/won" "$w/tied")"
touch -t 203001010000 "$w/dest/MEMORY.md"
check_eq "winners: a tie loses to a newer dest index" "$(printf 'new.md\nwon.md')" \
  "$("$SCRIPT" winners "$w/src/MEMORY.md" "$w/dest/MEMORY.md" "$w/won" "$w/tied")"
# Callers pass the lists as pipes (<(...)), readable once: every key must
# still see them, not just the first.
printf '%s\n' '- [w](won.md)' '- [w2](won2.md)' '- [t](tied.md)' '- [t2](tied2.md)' > "$w/src/MEMORY.md"
touch "$w/dest/won2.md" "$w/dest/tied2.md"
touch -t 202001010000 "$w/dest/MEMORY.md"
check_eq "winners: lists given as pipes reach every key" "$(printf 'won.md\nwon2.md\ntied.md\ntied2.md')" \
  "$("$SCRIPT" winners "$w/src/MEMORY.md" "$w/dest/MEMORY.md" \
      <(printf '%s\n' "$w/src/won.md" "$w/src/won2.md") <(printf '%s\n' "$w/src/tied.md" "$w/src/tied2.md"))"

echo ""
echo "Passed: $pass, Failed: $fail"
[[ "$fail" -eq 0 ]]
