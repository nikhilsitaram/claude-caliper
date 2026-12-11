#!/usr/bin/env bash
# Tests for skills/queue/scripts/date-compat.sh (GNU/BSD `date` portability) and
# the inline copy in statusline-wrapper.sh.
#
# Both branches run on any host: a fake `date` on PATH speaks one flavor's CLI
# (gnu: --version, -d @N / -d <text>; busybox: gnu without --version; bsd: -r N,
# -j [-f <fmt> <text>]) and rejects the others', translating each call to the
# real `date`, whatever its flavor. The consumers must print the same under each.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
COMPAT="$REPO_ROOT/skills/queue/scripts/date-compat.sh"
COMPUTE_FIRE="$REPO_ROOT/skills/queue/scripts/compute-fire.sh"
CHECK_USAGE="$REPO_ROOT/skills/usage-guard/scripts/check-usage.sh"
WRAPPER="$REPO_ROOT/skills/queue/scripts/statusline-wrapper.sh"

pass=0; fail=0
DIR="$(mktemp -d)"; trap 'rm -rf "$DIR"' EXIT
assert() {
  local desc="$1" cond="$2"
  if eval "$cond"; then echo "PASS: $desc"; pass=$((pass+1))
  else echo "FAIL: $desc"; echo "  cond: $cond"; fail=$((fail+1)); fi
}

REAL_DATE="$(command -v date)"
if "$REAL_DATE" -j +%s >/dev/null 2>&1; then REAL_FLAVOR=bsd; else REAL_FLAVOR=gnu; fi
export REAL_DATE REAL_FLAVOR

mkdir -p "$DIR/bin"
cat > "$DIR/bin/date" <<'EOF'
#!/usr/bin/env bash
# Fake date: accepts only $FAKE_FLAVOR's options, runs the real $REAL_DATE.
printf '%s\n' "$*" >> "$FAKE_LOG"
real_fmt() {
  if [ "$REAL_FLAVOR" = gnu ]; then "$REAL_DATE" -d "@$1" "$2"; else "$REAL_DATE" -r "$1" "$2"; fi
}
real_parse() {
  if [ "$REAL_FLAVOR" = gnu ]; then "$REAL_DATE" -d "$1" "$2"
  else "$REAL_DATE" -j -f '%Y-%m-%d %H:%M:%S' "$1" "$2"; fi
}
case "$FAKE_FLAVOR:${1:-}" in
  gnu:--version) echo "date (GNU coreutils) fake" ;;
  gnu:-d|busybox:-d) case "$2" in @*) real_fmt "${2#@}" "$3" ;; *) real_parse "$2" "$3" ;; esac ;;
  bsd:-r) real_fmt "$2" "$3" ;;
  bsd:-j) case "${2:-}" in +*) exec "$REAL_DATE" "${@:2}" ;; esac
          [ "$2" = -f ] && [ "$3" = '%Y-%m-%d %H:%M:%S' ] \
            || { echo "fake bsd date: unsupported -j form" >&2; exit 1; }
          # Real BSD strptime rejects text that doesn't match the format.
          [[ "$4" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2}$ ]] \
            || { echo "date: illegal time format" >&2; exit 1; }
          real_parse "$4" "$5" ;;
  *:|*:+*) exec "$REAL_DATE" "$@" ;;
  *) echo "fake $FAKE_FLAVOR date: unsupported option $1" >&2; exit 1 ;;
esac
EOF
chmod +x "$DIR/bin/date"
export FAKE_LOG="$DIR/fake.log"

# In a subshell with the fake on PATH as <flavor>, source the helper and eval $2.
with() {
  local flavor="$1" code="$2"
  ( export PATH="$DIR/bin:$PATH" FAKE_FLAVOR="$flavor"; . "$COMPAT"; eval "$code" )
}

# --- Detection on the real date, with a file named 0 in the cwd ---
# GNU `date -r 0` reads that file's mtime and succeeds: a probe built on it
# would call GNU date BSD.
mkdir -p "$DIR/cwd"; touch "$DIR/cwd/0"
got="$(cd "$DIR/cwd" && . "$COMPAT" && echo "$DATE_FLAVOR")"
assert "real date detected as $REAL_FLAVOR, even with a file named 0 in cwd" '[[ "$got" == "$REAL_FLAVOR" ]]'

for flavor in gnu busybox bsd; do
  : > "$FAKE_LOG"
  want=$flavor; [ "$flavor" = busybox ] && want=gnu   # BusyBox takes -d @N like GNU
  assert "$flavor: detected as $want" '[[ "$(with $flavor "echo \$DATE_FLAVOR")" == "$want" ]]'
  assert "$flavor: epoch_fmt in UTC" \
    '[[ "$(with $flavor "TZ=UTC epoch_fmt 0 \"+%Y-%m-%d %H:%M:%S\"")" == "1970-01-01 00:00:00" ]]'
  # Asia/Kolkata is UTC+5:30: local minutes differ from UTC minutes, which the
  # compute-fire :00/:30 dodge relies on.
  assert "$flavor: epoch_fmt uses the local zone (UTC+5:30)" \
    '[[ "$(with $flavor "TZ=Asia/Kolkata epoch_fmt 0 +%H:%M")" == "05:30" ]]'
  assert "$flavor: local_to_epoch in UTC+5:30" \
    '[[ "$(with $flavor "TZ=Asia/Kolkata local_to_epoch \"1970-01-01 05:30:00\"")" == "0" ]]'
  # UTC: in a local fall-back hour the wall-clock time is ambiguous.
  t=$(( $(date +%s) / 60 * 60 ))
  assert "$flavor: epoch -> wall -> epoch round-trips" \
    '[[ "$(with $flavor "export TZ=UTC; local_to_epoch \"\$(epoch_fmt $t \"+%Y-%m-%d %H:%M:%S\")\"")" == "$t" ]]'
  assert "$flavor: local_to_epoch rejects other formats" \
    '! with $flavor "local_to_epoch tomorrow" >/dev/null 2>&1'
  if [ "$want" = gnu ]; then
    assert "$flavor: formats with -d @N" 'grep -qx -- "-d @0 +%H:%M" "$FAKE_LOG"'
  else
    assert "bsd: formats with -r N"    'grep -qx -- "-r 0 +%H:%M" "$FAKE_LOG"'
    assert "bsd: parses with -j -f"    'grep -q -- "^-j -f %Y-%m-%d %H:%M:%S 1970-01-01 05:30:00 +%s$" "$FAKE_LOG"'
  fi
done

# --- The consumers print the same under either flavor ---
now="$(date +%s)"
future=$(( (now/3600 + 2)*3600 + 28*60 ))   # +90s rounds onto :30 -> the dodge path
target=$(( (now/3600 + 3)*3600 + 15*60 + 42 ))
STATE="$DIR/state.json"
printf '{"resets_at":%s,"used_percentage":40,"captured_at":%s}' "$future" "$now" > "$STATE"
# Drop the lines that depend on when the run happens.
consumers() {
  {
    "$COMPUTE_FIRE"
    "$COMPUTE_FIRE" --epoch "$target"
    "$COMPUTE_FIRE" --epoch 1 2>&1 || true
    "$CHECK_USAGE" 50 || true
    printf '{"rate_limits":{"five_hour":{"resets_at":%s,"used_percentage":40.5}}}' "$future" \
      | QUEUE_STATE_FILE="$DIR/wrapper-state.json" "$WRAPPER"
  } 2>&1 | grep -vE '^(SECONDS_AWAY|MINUTES_AWAY|CAPTURED_AGE_SEC|RESETS_IN_MIN)='
}
export QUEUE_STATE_FILE="$STATE"
real_out="$(consumers)"
gnu_out="$(PATH="$DIR/bin:$PATH" FAKE_FLAVOR=gnu consumers)"
busybox_out="$(PATH="$DIR/bin:$PATH" FAKE_FLAVOR=busybox consumers)"
bsd_out="$(PATH="$DIR/bin:$PATH" FAKE_FLAVOR=bsd consumers)"
assert "consumers produce output"          '[[ "$real_out" == *"CRON="* && "$real_out" == *"RESETS_AT_HUMAN="* && "$real_out" == *"(resets "* ]]'
assert "no date errors in consumer output" '[[ "$real_out$gnu_out$busybox_out$bsd_out" != *"unsupported"* && "$real_out" != *"No such file"* ]]'
assert "gnu output == real output"         '[[ "$gnu_out" == "$real_out" ]]'
assert "busybox output == real output"     '[[ "$busybox_out" == "$real_out" ]]'
assert "bsd output == real output"         '[[ "$bsd_out" == "$real_out" ]]'
if [[ "$bsd_out" != "$real_out" ]]; then diff <(echo "$real_out") <(echo "$bsd_out") || true; fi

echo
echo "date-compat: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
