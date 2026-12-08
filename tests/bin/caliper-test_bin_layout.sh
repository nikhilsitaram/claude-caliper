#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
pass=0
fail=0

check() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then
    echo "PASS: $desc"
    pass=$((pass + 1))
  else
    echo "FAIL: $desc"
    fail=$((fail + 1))
  fi
}

check "bin/validate-plan exists" test -f "$REPO_ROOT/bin/validate-plan"
check "bin/caliper-settings exists" test -f "$REPO_ROOT/bin/caliper-settings"
check "bin/seed-agent-memory exists" test -f "$REPO_ROOT/bin/seed-agent-memory"
check "bin/sync-agent-memory exists" test -f "$REPO_ROOT/bin/sync-agent-memory"
check "bin/caliper-main-root exists" test -f "$REPO_ROOT/bin/caliper-main-root"
check "bin/clear-worktree-scratch exists" test -f "$REPO_ROOT/bin/clear-worktree-scratch"
check "bin/caliper-draft exists" test -f "$REPO_ROOT/bin/caliper-draft"
check "bin/delete-merged-branch exists" test -f "$REPO_ROOT/bin/delete-merged-branch"
check "bin/caliper-wait-pr exists" test -f "$REPO_ROOT/bin/caliper-wait-pr"
check "bin/caliper-pr-at-bar exists" test -f "$REPO_ROOT/bin/caliper-pr-at-bar"
check "bin/caliper-coordinate exists" test -f "$REPO_ROOT/bin/caliper-coordinate"
check "bin/caliper-phase-dispatch exists" test -f "$REPO_ROOT/bin/caliper-phase-dispatch"
check "bin/caliper-python-bootstrap exists" test -f "$REPO_ROOT/bin/caliper-python-bootstrap"
check "bin/caliper-pull-main exists" test -f "$REPO_ROOT/bin/caliper-pull-main"
check "bin/caliper-commit-memory exists" test -f "$REPO_ROOT/bin/caliper-commit-memory"
check "bin/caliper-skew-check exists" test -f "$REPO_ROOT/bin/caliper-skew-check"
check "bin/caliper-memory-index exists" test -f "$REPO_ROOT/bin/caliper-memory-index"
check "bin/caliper-gh-pr exists" test -f "$REPO_ROOT/bin/caliper-gh-pr"
check "bin/validate-plan is executable" test -x "$REPO_ROOT/bin/validate-plan"
check "bin/caliper-settings is executable" test -x "$REPO_ROOT/bin/caliper-settings"
check "bin/seed-agent-memory is executable" test -x "$REPO_ROOT/bin/seed-agent-memory"
check "bin/sync-agent-memory is executable" test -x "$REPO_ROOT/bin/sync-agent-memory"
check "bin/caliper-main-root is executable" test -x "$REPO_ROOT/bin/caliper-main-root"
check "bin/clear-worktree-scratch is executable" test -x "$REPO_ROOT/bin/clear-worktree-scratch"
check "bin/caliper-draft is executable" test -x "$REPO_ROOT/bin/caliper-draft"
check "bin/delete-merged-branch is executable" test -x "$REPO_ROOT/bin/delete-merged-branch"
check "bin/caliper-wait-pr is executable" test -x "$REPO_ROOT/bin/caliper-wait-pr"
check "bin/caliper-pr-at-bar is executable" test -x "$REPO_ROOT/bin/caliper-pr-at-bar"
check "bin/caliper-coordinate is executable" test -x "$REPO_ROOT/bin/caliper-coordinate"
check "bin/caliper-phase-dispatch is executable" test -x "$REPO_ROOT/bin/caliper-phase-dispatch"
check "bin/caliper-python-bootstrap is executable" test -x "$REPO_ROOT/bin/caliper-python-bootstrap"
check "bin/caliper-pull-main is executable" test -x "$REPO_ROOT/bin/caliper-pull-main"
check "bin/caliper-commit-memory is executable" test -x "$REPO_ROOT/bin/caliper-commit-memory"
check "bin/caliper-skew-check is executable" test -x "$REPO_ROOT/bin/caliper-skew-check"
check "bin/caliper-memory-index is executable" test -x "$REPO_ROOT/bin/caliper-memory-index"
check "bin/caliper-gh-pr is executable" test -x "$REPO_ROOT/bin/caliper-gh-pr"
check "retired bin/link-agent-memory is gone" test ! -e "$REPO_ROOT/bin/link-agent-memory"
check "scripts/ directory does not exist" test ! -d "$REPO_ROOT/scripts"
check_shebang() {
  local line
  line="$(head -1 "$1")"
  test "$line" = "#!/usr/bin/env bash"
}
check "bin/validate-plan has bash shebang" check_shebang "$REPO_ROOT/bin/validate-plan"
check "bin/caliper-settings has bash shebang" check_shebang "$REPO_ROOT/bin/caliper-settings"
check "bin/seed-agent-memory has bash shebang" check_shebang "$REPO_ROOT/bin/seed-agent-memory"
check "bin/sync-agent-memory has bash shebang" check_shebang "$REPO_ROOT/bin/sync-agent-memory"
check "bin/caliper-main-root has bash shebang" check_shebang "$REPO_ROOT/bin/caliper-main-root"
check "bin/clear-worktree-scratch has bash shebang" check_shebang "$REPO_ROOT/bin/clear-worktree-scratch"
check "bin/caliper-draft has bash shebang" check_shebang "$REPO_ROOT/bin/caliper-draft"
check "bin/delete-merged-branch has bash shebang" check_shebang "$REPO_ROOT/bin/delete-merged-branch"
check "bin/caliper-wait-pr has bash shebang" check_shebang "$REPO_ROOT/bin/caliper-wait-pr"
check "bin/caliper-pr-at-bar has bash shebang" check_shebang "$REPO_ROOT/bin/caliper-pr-at-bar"
check "bin/caliper-coordinate has bash shebang" check_shebang "$REPO_ROOT/bin/caliper-coordinate"
check "bin/caliper-phase-dispatch has bash shebang" check_shebang "$REPO_ROOT/bin/caliper-phase-dispatch"
check "bin/caliper-python-bootstrap has bash shebang" check_shebang "$REPO_ROOT/bin/caliper-python-bootstrap"
check "bin/caliper-pull-main has bash shebang" check_shebang "$REPO_ROOT/bin/caliper-pull-main"
check "bin/caliper-commit-memory has bash shebang" check_shebang "$REPO_ROOT/bin/caliper-commit-memory"
check "bin/caliper-skew-check has bash shebang" check_shebang "$REPO_ROOT/bin/caliper-skew-check"
check "bin/caliper-memory-index has bash shebang" check_shebang "$REPO_ROOT/bin/caliper-memory-index"
check "bin/caliper-gh-pr has bash shebang" check_shebang "$REPO_ROOT/bin/caliper-gh-pr"

echo ""
echo "Results: $pass passed, $fail failed"
test "$fail" -eq 0
