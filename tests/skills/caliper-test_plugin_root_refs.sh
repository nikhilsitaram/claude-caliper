#!/usr/bin/env bash
# ${CLAUDE_PLUGIN_ROOT} is substituted only in a SKILL.md body (at skill
# invocation). A supporting file the agent Reads keeps the literal, which bash
# expands to "" — "${CLAUDE_PLUGIN_ROOT}/bin/x" becomes /bin/x (exit 127).
# Guard: references live only in SKILL.md, and each named bin exists.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$REPO_ROOT"

pass=0
fail=0
ok() { echo "PASS: $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }

# shellcheck disable=SC2016  # literal ${CLAUDE_PLUGIN_ROOT} is the search term
LIT='${CLAUDE_PLUGIN_ROOT}'

while IFS= read -r f; do
  if [[ "$(basename "$f")" == SKILL.md ]]; then
    ok "substituted file: $f"
  else
    bad "$LIT in a file that is not a SKILL.md body (not substituted): $f"
  fi
done < <(grep -rlF "$LIT" skills agents)

while IFS= read -r name; do
  if [[ -x "bin/$name" ]]; then ok "referenced bin exists: $name"; else bad "referenced bin missing: bin/$name"; fi
done < <(grep -rhoE '\$\{CLAUDE_PLUGIN_ROOT\}/bin/[A-Za-z0-9_-]+' skills | sed 's|.*/bin/||' | sort -u)

if grep -qF "\"$LIT/bin/caliper-skew-check\"" skills/pr-merge/SKILL.md; then
  ok "pr-merge runs caliper-skew-check by its loaded-version path"
else
  bad "pr-merge does not run \"$LIT/bin/caliper-skew-check\""
fi

echo ""
echo "Results: $pass passed, $fail failed"
test "$fail" -eq 0
