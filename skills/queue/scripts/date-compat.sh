#!/usr/bin/env bash
# date-compat.sh — epoch <-> local-time helpers that work on both GNU (Linux)
# and BSD (macOS) `date`, sourced by compute-fire.sh and check-usage.sh. NOT
# executable on its own. statusline-wrapper.sh inlines its own epoch -> HH:MM
# conversion — users copy that wrapper out of the plugin, so it can't source this.
#
# The flavor is detected once, at source time. Only BSD date has -j ("don't set
# the clock"); GNU, uutils and BusyBox reject it, and all three take -d @N.
# --version would send BusyBox to the BSD branch. Don't probe with `date -r 0`
# (GNU reads the mtime of a FILE named 0, so it succeeds whenever one sits in the
# cwd) or `date -d @0` (on BSD, -d is a different option).
if date -j +%s >/dev/null 2>&1; then DATE_FLAVOR=bsd; else DATE_FLAVOR=gnu; fi

# epoch_fmt <epoch> <+format> — print a Unix epoch as local time, like
# `date -r <epoch> <+format>` on BSD.
epoch_fmt() {
  if [ "$DATE_FLAVOR" = gnu ]; then date -d "@$1" "$2"
  else date -r "$1" "$2"; fi
}

# local_to_epoch '<YYYY-MM-DD HH:MM:SS>' — print the epoch of a local
# wall-clock time, like `date -j -f '%Y-%m-%d %H:%M:%S' <text> +%s` on BSD.
# Non-zero on malformed text. GNU `date -d` parses far more than this one
# format, so the shape is checked first to fail where BSD would. A time inside
# a DST spring-forward gap fails on GNU but is normalized on BSD.
local_to_epoch() {
  if [ "$DATE_FLAVOR" = gnu ]; then
    [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2}$ ]] || return 1
    date -d "$1" +%s
  else
    date -j -f '%Y-%m-%d %H:%M:%S' "$1" +%s
  fi
}
