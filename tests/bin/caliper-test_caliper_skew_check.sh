#!/usr/bin/env bash
# caliper-skew-check: a skill calls it by its loaded version's absolute path;
# it passes only when the caliper bins the Bash PATH resolves come from that
# same directory (issue #358: mid-session plugin update leaves PATH on the old
# version while skills load the new one).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$REPO_ROOT/bin/caliper-skew-check"

pass=0
fail=0
TMPDIR_BASE="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_BASE"' EXIT
BASE="$(cd "$TMPDIR_BASE" && pwd -P)"
SYS=/usr/bin:/bin

check_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    echo "PASS: $desc"; pass=$((pass + 1))
  else
    echo "FAIL: $desc (expected=[$expected] actual=[$actual])"; fail=$((fail + 1))
  fi
}

check_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    echo "PASS: $desc"; pass=$((pass + 1))
  else
    echo "FAIL: $desc (missing [$needle] in [$haystack])"; fail=$((fail + 1))
  fi
}

stub() { printf '#!/usr/bin/env bash\nexit 0\n' > "$1"; chmod +x "$1"; }

# A plugin cache shaped like the real one: the loaded version ships this
# script; the session-start version is an older release, with or without its
# own (stale) copy of the check.
NEW="$BASE/cache/caliper/9.1.0/bin"
OLD="$BASE/cache/caliper/9.0.0/bin"
OLD_WITH_CHECK="$BASE/cache/caliper/9.0.5/bin"
mkdir -p "$NEW" "$OLD" "$OLD_WITH_CHECK" "$BASE/empty"
cp "$SCRIPT" "$NEW/caliper-skew-check"
stub "$NEW/caliper-main-root"
stub "$OLD/caliper-main-root"
stub "$OLD_WITH_CHECK/caliper-main-root"
stub "$OLD_WITH_CHECK/caliper-skew-check"
ln -s "$NEW" "$BASE/new-link"

# run <PATH> -> sets rc, out (stdout), err (stderr)
run() {
  set +e
  out="$(PATH="$1" "$NEW/caliper-skew-check" 2>"$BASE/err")"
  rc=$?
  set -e
  err="$(cat "$BASE/err")"
}

run "$NEW:$SYS"
check_eq "PATH on the loaded version: exit 0" 0 "$rc"
check_eq "PATH on the loaded version: no stderr" "" "$err"
check_contains "PATH on the loaded version: OK names the dir" "$NEW" "$out"

run "$BASE/new-link:$SYS"
check_eq "symlinked path to the loaded version: exit 0" 0 "$rc"

run "$NEW:$OLD:$SYS"
check_eq "loaded version first, older later on PATH: exit 0" 0 "$rc"

run "$OLD:$SYS"
check_eq "PATH on an older version (missing bins): exit 1" 1 "$rc"
check_contains "skew message names the PATH dir" "$OLD" "$err"
check_contains "skew message names the loaded dir" "$NEW" "$err"
check_contains "skew message says restart" "restart Claude Code" "$err"
check_contains "skew message says reload does not fix it" "/reload-plugins" "$err"
check_eq "skew: nothing on stdout" "" "$out"
check_contains "skew message covers a non-update cause that persists after restart" "persists after a restart" "$err"

run "$OLD_WITH_CHECK:$SYS"
check_eq "PATH on an older version that has its own check (stale bins): exit 1" 1 "$rc"

run "$OLD:$NEW:$SYS"
check_eq "older version shadows the loaded one on PATH: exit 1" 1 "$rc"

run "$BASE/empty:$SYS"
check_eq "no caliper bins on PATH: exit 2" 2 "$rc"
check_contains "not-on-PATH message names the loaded dir" "$NEW" "$err"
check_contains "not-on-PATH message says bins are missing from PATH" "not on the Bash PATH" "$err"
check_contains "not-on-PATH message says restart first" "restart Claude Code" "$err"

echo ""
echo "Results: $pass passed, $fail failed"
test "$fail" -eq 0
