# queue

Schedule commands to fire later **in the same Claude Code session**, via a
one-shot `CronCreate` job. By default it fires ~90 seconds after the current
5-hour usage window resets (so deferred work lands on fresh quota); you can also
give an explicit time/duration (`/queue in 2h …`, `/queue 3pm …`,
`/queue 10am tomorrow …`).

Pairs with the `usage-guard` skill, which reads the same usage state.

## Requirement: the statusline tap

The usage-window reset times (`rate_limits.five_hour.resets_at`,
`rate_limits.seven_day.resets_at`) and percent used are exposed by Claude Code
**only** in the JSON piped to your `statusLine` command's stdin — not in any file
or CLI. So reset-mode depends on a thin statusline wrapper that captures those
fields to a state file on the way through to your real statusline renderer.

`scripts/statusline-wrapper.sh` does exactly that: it reads stdin once and writes
both rolling windows to a state file. It then renders the statusline itself — a
compact `dir (branch) · model · 5h NN% (resets HH:MM)` line — so **no external
statusline tool is required**. If you already use a statusline renderer
(ccstatusline or anything else), set `QUEUE_STATUSLINE` and the wrapper forwards
the same stdin to it instead of rendering its own line.

### State is keyed per session

The state file is **per session**: the wrapper writes
`<state dir>/state.d/<session_id>.json`, keying on the `session_id` the
statusline payload carries. The state dir is `$CLAUDE_CONFIG_DIR/queue`, or
`~/.claude/queue` when `CLAUDE_CONFIG_DIR` is unset; the wrapper and every reader
resolve it the same way. Per-session keying matters because that dir is shared by
every Claude session using the config dir — and a session signed into a *different*
account or plan reports *its* usage. Without per-session keying, such a session
could overwrite yours (e.g. a payload with no `five_hour` window nulled the 5h
reading; a foreign weekly percentage on the same Monday reset silently replaced
yours). The consumer scripts read your own session's file (via
`$CLAUDE_CODE_SESSION_ID`), falling back to the freshest file with a numeric
reading, then a legacy `state.json`. Files untouched for >24h are pruned.

This own-session match relies on the statusline payload's `session_id` (which
keys the write) equalling the reader's `$CLAUDE_CODE_SESSION_ID` — Claude Code
populates both from the same session UUID, so they match for a consumer running
in the **same session** that renders the statusline (where queue/usage-guard run
them). A consumer invoked inside a **dispatched subagent** has its own session id
and no own file, so it drops to the freshest-numeric fallback — which on a
multi-account machine can be another session's number. The consumer scripts emit
`SOURCE=own|fallback|legacy|pinned` so a non-`own` (weaker) read is visible.

### State-file shape (each per-session file)

```jsonc
{
  "resets_at": 1782824400,      // five_hour reset (epoch); top-level for backcompat
  "used_percentage": 40.5,      // five_hour percent (null if absent)
  "captured_at": 1782820000,    // when the wrapper last wrote (staleness signal)
  "seven_day": {                // always written; fields null when that window is absent
    "resets_at": 1783429200,
    "used_percentage": 12.3
  }
}
```

The two windows are independent — either may be `null` while the other is present.
`five_hour` stays at the top level so existing consumers are unaffected; the
consumer scripts select the window with `--window 5h|7d` (default `5h`).

### Wiring it in

Point your `statusLine` command at the wrapper. Because plugin cache paths change
on update, the robust setup is to copy the wrapper to a stable location and point
`settings.json` there. The copy doesn't update itself: copy it again after a
plugin update. With a non-default `CLAUDE_CONFIG_DIR`, use that dir in place of
`~/.claude` below. Don't set `QUEUE_STATE_FILE`/`QUEUE_STATE_DIR` on the
`statusLine` command alone — the readers run in the session and wouldn't see it,
so they'd read a different dir (`check-usage.sh` prints the `STATE_FILE=` it read).

```bash
mkdir -p ~/.claude/queue
cp "<plugin>/skills/queue/scripts/statusline-wrapper.sh" ~/.claude/queue/
chmod +x ~/.claude/queue/statusline-wrapper.sh
```

```jsonc
// ~/.claude/settings.json
"statusLine": {
  "type": "command",
  "command": "bash ~/.claude/queue/statusline-wrapper.sh",
  "padding": 0,
  "refreshInterval": 10
}
```

With nothing else configured the wrapper renders its own line. Already running a
custom statusline? Set `QUEUE_STATUSLINE` to it and the wrapper forwards stdin to
that command instead:

```bash
# any renderer:
QUEUE_STATUSLINE="my-statusline --flags" bash ~/.claude/queue/statusline-wrapper.sh
# ccstatusline specifically:
QUEUE_STATUSLINE="bunx -y ccstatusline@latest" bash ~/.claude/queue/statusline-wrapper.sh
```

Set it via the `statusLine.command`'s `env`, or export it before Claude starts.

Give the terminal ~10–15 s to render once, then confirm:

```bash
cat ~/.claude/queue/state.d/*.json   # per-session; see "State-file shape" above
```

`rate_limits` (both windows) only appears for Pro/Max subscribers, after the
first API response of a session.

## Configuration (env)

| Var | Default | Purpose |
|-----|---------|---------|
| `QUEUE_STATE_DIR` | `$CLAUDE_CONFIG_DIR/queue`, else `~/.claude/queue` | Directory holding per-session state under `state.d/` |
| `QUEUE_STATE_FILE` | _(unset)_ | Pin a single legacy state file instead of per-session keying (back-compat / tests) |
| `QUEUE_STATUSLINE` | _(unset)_ | External statusline command to forward stdin to; unset renders the built-in line |

## Notes & limits

- **Session-only by default** — `CronCreate` jobs live in memory and die when
  Claude exits (pass `durable: true` to persist). They fire only while the REPL
  is idle.
- The fire time dodges the `:00`/`:30` minute marks in reset mode, because
  `CronCreate` fires one-shots landing there up to 90 s early.
- Cron is **minute-granular**; sub-minute durations bump to the next whole minute.

## Files

- `SKILL.md` — model-facing instructions.
- `scripts/compute-fire.sh` — resolves reset time (or an explicit epoch) into a one-shot cron expression.
- `scripts/statusline-wrapper.sh` — the statusline tap.
- `scripts/date-compat.sh` — epoch/local-time helpers for GNU and BSD `date`.

Tests: `tests/queue/caliper-test_compute_fire.sh` (compute-fire unit tests),
`tests/queue/caliper-test_statusline_seam.sh` (end-to-end: wrapper → state file →
both consumers) and `tests/queue/caliper-test_config_dir.sh` (state-dir
resolution under `CLAUDE_CONFIG_DIR`).
