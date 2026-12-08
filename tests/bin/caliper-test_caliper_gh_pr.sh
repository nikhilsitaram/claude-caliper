#!/usr/bin/env bash
set -euo pipefail

# Tests for bin/caliper-gh-pr: the REST reads behind caliper-wait-pr and
# caliper-pr-at-bar. A fake gh serves REST fixtures. The merged-PR fixture is a
# trimmed real response (this repo's PR #368), so the mapping is checked against
# GitHub's shapes rather than shapes this file invented.

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$REPO_ROOT/bin/caliper-gh-pr"

pass=0
fail=0
BASE="$(mktemp -d)"
trap 'rm -rf "$BASE"' EXIT
FAKE="$BASE/fake"
export FAKE

check_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    echo "PASS: $desc"; pass=$((pass + 1))
  else
    echo "FAIL: $desc (expected=[$expected] actual=[$actual])"; fail=$((fail + 1))
  fi
}
yes_no() { if "$@"; then echo yes; else echo no; fi; }

# Fake gh: each read serves $FAKE/<name>.json; a <name>.err file makes that
# read fail with its text on stderr. check-runs may hold several pages, one
# JSON document each, as `gh api --paginate` prints them.
mkdir -p "$BASE/bin"
cat > "$BASE/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE/argv"
case "$*" in
  "api graphql"*) f=graphql ;;
  *ccr/review_threads*) f=ccr ;;
  *check-runs*) f=runs ;;
  *"/status"*) f=status ;;
  *"/pulls/"*) f=pull ;;
  *"/commits/"*) f=commit ;;
  *) echo "fake gh: unexpected call: $*" >&2; exit 99 ;;
esac
if [[ -f "$FAKE/$f.err" ]]; then cat "$FAKE/$f.err" >&2; exit 1; fi
cat "$FAKE/$f.json"
EOF
chmod +x "$BASE/bin/gh"
export PATH="$BASE/bin:$PATH"

SHA="45412c0e189c67e381705d8d801759f0c3267558"
reset() {  # PR #368 as GitHub served it after merge
  rm -rf "$FAKE"; mkdir -p "$FAKE"
  cat > "$FAKE/pull.json" <<JSON
{"base":{"ref":"main"},"head":{"ref":"coordinate-route-findings","sha":"$SHA"},"mergeable":null,"mergeable_state":"unknown","merged":true,"state":"closed","body":"x"}
JSON
  cat > "$FAKE/runs.json" <<'JSON'
{"total_count":3,"check_runs":[{"app":{"slug":"coderabbitai"},"conclusion":"neutral","name":"CodeRabbit","status":"completed"},{"app":{"slug":"github-actions"},"conclusion":"success","name":"version-bump","status":"completed"},{"app":{"slug":"github-actions"},"conclusion":"success","name":"test","status":"completed"}]}
JSON
  echo '{"state":"pending","statuses":[]}' > "$FAKE/status.json"
  echo '{"commit":{"committer":{"date":"2026-12-07T20:46:12Z"}}}' > "$FAKE/commit.json"
}

run() {
  set +e
  OUT="$("$SCRIPT" "$@" 2>"$BASE/err")"
  RC=$?
  set -e
  ERR="$(cat "$BASE/err")"
}
j() { jq -cr "$1" <<<"$OUT"; }

check_eq "script is executable" yes "$(yes_no test -x "$SCRIPT")"
check_eq "script has bash shebang" "#!/usr/bin/env bash" "$(head -1 "$SCRIPT")"

echo "=== usage ==="
reset
run; check_eq "no arguments -> 64" 64 "$RC"
run view; check_eq "no PR -> 64" 64 "$RC"
run view abc; check_eq "non-numeric PR -> 64" 64 "$RC"
run bogus 7; check_eq "unknown subcommand -> 64" 64 "$RC"

echo "=== view: a merged PR (real response) ==="
reset; run view 368
check_eq "exit 0" 0 "$RC"
check_eq "merged reads MERGED, not CLOSED" MERGED "$(j .state)"
check_eq "null mergeable reads UNKNOWN" UNKNOWN "$(j .mergeable)"
check_eq "mergeable_state upper-cased" UNKNOWN "$(j .mergeStateStatus)"
check_eq "head and base" "$SHA main" "$(j '"\(.headRefOid) \(.baseRefName)"')"
check_eq "head commit date" '[{"oid":"'"$SHA"'","committedDate":"2026-12-07T20:46:12Z"}]' "$(j .commits)"
check_eq "checks bucketed as gh pr checks does" \
  "CodeRabbit:NEUTRAL:skipping,test:SUCCESS:pass,version-bump:SUCCESS:pass" \
  "$(j '[.checks[] | "\(.name):\(.state):\(.bucket)"] | sort | join(",")')"
check_eq "workflowName empty for a non-Actions app, set for Actions" \
  'CodeRabbit=,test=github-actions,version-bump=github-actions' \
  "$(j '[.statusCheckRollup[] | "\(.name)=\(.workflowName)"] | sort | join(",")')"
check_eq "no partialError on a full read" null "$(j .partialError)"
check_eq "reads the PR by number" yes "$(yes_no grep -q '^api repos/{owner}/{repo}/pulls/368$' "$FAKE/argv")"
check_eq "check runs read for the head commit, paginated" yes \
  "$(yes_no grep -q "^api --paginate repos/{owner}/{repo}/commits/$SHA/check-runs" "$FAKE/argv")"
check_eq "never calls GraphQL" no "$(yes_no grep -q graphql "$FAKE/argv")"

echo "=== view: open PR, every bucket ==="
reset
jq -c '.merged = false | .state = "open" | .mergeable = true | .mergeable_state = "clean"' "$FAKE/pull.json" > "$FAKE/p" && mv "$FAKE/p" "$FAKE/pull.json"
cat > "$FAKE/runs.json" <<'JSON'
{"check_runs":[{"app":{"slug":"github-actions"},"name":"a","status":"in_progress","conclusion":null},{"app":{"slug":"github-actions"},"name":"b","status":"completed","conclusion":"failure"}]}
{"check_runs":[{"app":{"slug":"github-actions"},"name":"g","status":"completed","conclusion":"startup_failure"},{"app":{"slug":"github-actions"},"name":"c","status":"completed","conclusion":"cancelled"},{"app":{"slug":"github-actions"},"name":"d","status":"completed","conclusion":"timed_out"},{"app":{"slug":"github-actions"},"name":"e","status":"completed","conclusion":"skipped"},{"app":null,"name":"f","status":"queued","conclusion":null}]}
JSON
echo '{"state":"failure","statuses":[{"context":"ci/x","state":"failure"},{"context":"ci/y","state":"pending"},{"context":"ci/z","state":"success"}]}' > "$FAKE/status.json"
run view 7
check_eq "open PR" OPEN "$(j .state)"
check_eq "mergeable true -> MERGEABLE" MERGEABLE "$(j .mergeable)"
check_eq "clean -> CLEAN" CLEAN "$(j .mergeStateStatus)"
check_eq "both check-run pages and the statuses are read" 10 "$(j '.checks | length')"
check_eq "buckets" \
  "a:pending,b:fail,c:cancel,ci/x:fail,ci/y:pending,ci/z:pass,d:fail,e:skipping,f:pending,g:fail" \
  "$(j '[.checks[] | "\(.name):\(.bucket)"] | sort | join(",")')"
check_eq "a run with no app has no workflowName (so it still blocks)" false \
  "$(j '.statusCheckRollup[] | select(.name == "f") | has("workflowName")')"
check_eq "statuses become StatusContexts" "ci/x:FAILURE,ci/y:PENDING,ci/z:SUCCESS" \
  "$(j '[.statusCheckRollup[] | select(.__typename == "StatusContext") | "\(.context):\(.state)"] | join(",")')"
jq -c '.mergeable = false | .mergeable_state = "dirty"' "$FAKE/pull.json" > "$FAKE/p" && mv "$FAKE/p" "$FAKE/pull.json"
run view 7
check_eq "mergeable false -> CONFLICTING" "CONFLICTING DIRTY" "$(j '"\(.mergeable) \(.mergeStateStatus)"')"
jq -c '.mergeable_state = null' "$FAKE/pull.json" > "$FAKE/p" && mv "$FAKE/p" "$FAKE/pull.json"
run view 7
check_eq "null mergeable_state -> UNKNOWN" "0 UNKNOWN" "$RC $(j .mergeStateStatus)"
check_eq "statuses are read paginated" yes "$(yes_no grep -q '^api --paginate .*/status' "$FAKE/argv")"
jq -c '.merged = false' "$FAKE/pull.json" > "$FAKE/p" && mv "$FAKE/p" "$FAKE/pull.json"
echo '{"check_runs":[]}' > "$FAKE/runs.json"; echo '{"statuses":[]}' > "$FAKE/status.json"
run view 7
check_eq "no checks registered -> empty list, not an error" "0 0" "$(j '"\(.checks | length) \(.statusCheckRollup | length)"')"

echo "=== view: a long PR body ==="
reset
head -c 3000000 /dev/zero | tr '\0' x | jq -Rc --slurpfile p "$FAKE/pull.json" '$p[0] + {body: .}' > "$FAKE/p" && mv "$FAKE/p" "$FAKE/pull.json"
run view 368
check_eq "a 3 MB body doesn't pass the argument-size limit" "0 MERGED" "$RC $(j .state)"

echo "=== view: partial and failed reads ==="
reset; echo "HTTP 502: Bad Gateway" > "$FAKE/runs.err"; run view 368
check_eq "checks unreadable: still exit 0" 0 "$RC"
check_eq "  ...state still read" MERGED "$(j .state)"
check_eq "  ...checks and rollup null" "null null" "$(j '"\(.checks) \(.statusCheckRollup)"')"
check_eq "  ...partialError says why" "checks: HTTP 502: Bad Gateway" "$(j .partialError)"
reset; echo "HTTP 502: Bad Gateway" > "$FAKE/commit.err"; run view 368
check_eq "head commit unreadable: commits null, checks kept" "null 3" "$(j '"\(.commits) \(.checks | length)"')"
check_eq "  ...partialError says why" "head commit: HTTP 502: Bad Gateway" "$(j .partialError)"
reset; echo "gh: Not Found (HTTP 404)" > "$FAKE/pull.err"; run view 368
check_eq "PR unreadable -> 1" 1 "$RC"
check_eq "  ...names the PR and gh's error" "caliper-gh-pr: cannot read PR 368: gh: Not Found (HTTP 404)" "$ERR"

echo "=== threads ==="
reset
echo '{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[{"isResolved":true,"comments":{"totalCount":1}}]}}}}}
{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[{"isResolved":false,"comments":{"totalCount":2}}]}}}}}' > "$FAKE/graphql.json"
run threads 368
check_eq "GraphQL pages flattened" '[{"isResolved":true,"comments":{"totalCount":1}},{"isResolved":false,"comments":{"totalCount":2}}]' "$(j .)"
check_eq "  ...the cloud route isn't asked" no "$(yes_no grep -q ccr "$FAKE/argv")"
# The cloud session's 403 (start of its real text) and its route's real shape.
echo 'gh: GitHub GraphQL is not available from Claude Code sessions; use the REST API (gh api repos/{owner}/{repo}/...). (HTTP 403)' > "$FAKE/graphql.err"
echo '[{"comment_ids":[11,12],"line":null,"outdated":true,"path":"a.py","resolved":false},{"comment_ids":[13],"line":4,"outdated":false,"path":"b.py","resolved":true},{"comment_ids":[14],"line":9,"outdated":false,"path":"c.py","resolved":false}]' > "$FAKE/ccr.json"
run threads 368
check_eq "GraphQL refused -> the cloud route, same shape" \
  '[{"isResolved":false,"comments":{"totalCount":2}},{"isResolved":true,"comments":{"totalCount":1}},{"isResolved":false,"comments":{"totalCount":1}}]' "$(j .)"
check_eq "  ...asked for this PR, paginated" yes "$(yes_no grep -q '^api --paginate repos/{owner}/{repo}/pulls/368/ccr/review_threads$' "$FAKE/argv")"
echo '[]' > "$FAKE/ccr.json"; run threads 368
check_eq "cloud route with no threads -> []" "0 []" "$RC $(j .)"
echo "gh: Not Found (HTTP 404)" > "$FAKE/ccr.err"; run threads 368
check_eq "both sources fail -> 1" 1 "$RC"
check_eq "  ...naming both errors" yes "$(yes_no grep -q 'graphql: gh: GitHub GraphQL is not available.*ccr route: gh: Not Found' <<<"$ERR")"

echo
echo "passed: $pass  failed: $fail"
[[ $fail -eq 0 ]]
