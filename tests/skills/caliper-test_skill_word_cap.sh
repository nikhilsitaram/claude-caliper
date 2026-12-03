#!/usr/bin/env bash
# CLAUDE.md "Token Efficiency": a SKILL.md is injected whole when it triggers;
# hard cap 2,500 words. Fails any skill over the cap.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CAP=2500

pass=0
fail=0
for f in "$REPO_ROOT"/skills/*/SKILL.md; do
  n="$(wc -w < "$f" | tr -d ' ')"
  rel="${f#"$REPO_ROOT"/}"
  if (( n <= CAP )); then
    echo "PASS: $rel ($n words)"; pass=$((pass + 1))
  else
    echo "FAIL: $rel has $n words, over the $CAP hard cap"; fail=$((fail + 1))
  fi
done

echo ""
echo "Results: $pass passed, $fail failed"
test "$fail" -eq 0
