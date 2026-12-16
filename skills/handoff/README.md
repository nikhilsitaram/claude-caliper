# handoff

Delegate scoped work to a **fresh, visible Claude session in a new iTerm2 pane**.
`/handoff` splits the iTerm2 pane it was invoked from (the cmd+d equivalent), launches a new
`claude` in the pane, and relays a self-contained brief to it over
[cross-session messaging](https://code.claude.com/docs/en/cross-session-messaging).
The result is a peer session you can watch and take over — unlike a background
subagent — without hand-typing the context into it.

Reach for it when you want a sibling session working alongside you: run a long
migration in one pane while you keep going, split off a focused sub-task, or fan
a chore out to a pane you can steer.

## Requirements

- **macOS + iTerm2 only.** The launcher drives iTerm2's AppleScript API via
  `osascript` and guards on `TERM_PROGRAM=iTerm.app`; it exits with a clear
  message in any other terminal or OS.
- **Claude Code ≥ 2.1.224** for cross-session messaging (the relay). The optional
  "tell me when it's done" notice (`notify_when_idle`) needs **≥ 2.1.236**.
- Cross-session messaging must not be disabled — no `SendMessage`/`ListAgents`
  deny rules, and the feature-flag env vars (`DISABLE_TELEMETRY`, `DO_NOT_TRACK`,
  etc.) left unset. See the docs' Availability section.

## First-run setup: macOS Automation permission

The first time the launcher tells iTerm2 to open a pane, macOS shows a one-time
**Automation** prompt ("… wants to control iTerm"). Approve it. This is an
out-of-band OS grant a plugin can't make for you — like the statusline tap the
`queue` skill needs. If it was denied earlier, re-enable it under **System
Settings → Privacy & Security → Automation**, then retry. Until it's granted the
launcher reports it couldn't create the pane.

## How it works

1. `scripts/spawn-pane.sh <slug> [cwd]` computes a unique session name
   (`<slug>-<suffix>`), splits the invoking iTerm2 session vertically (found by
   `$ITERM_SESSION_ID`, so the pane lands in handoff's own tab even if focus has
   moved to another tab), and types
   `claude --name <name> --settings '{"crossSessionInbound":"accept"}'` into the
   new pane. The `crossSessionInbound: accept` setting is what lets the relayed
   brief arrive without a hold dialog.
2. The script polls until the new `claude` process is up, so the caller confirms
   registration with a `ListAgents` check or two — never a poll loop.
3. Claude composes a self-contained brief and sends it in a single `SendMessage`
   to the new session's name, optionally subscribing `notify_when_idle`.
4. When the work is done, `scripts/close-pane.sh <SESSION_ID>` closes the pane by
   the iTerm2 id the launcher printed: Ctrl-C three times, then close. It never
   matches by pane contents, which fails once the name scrolls out of the buffer.

5. To reopen a closed pane, `scripts/spawn-pane.sh --resume <name|uuid> [cwd]`
   looks the session up in `<CLAUDE_CONFIG_DIR or ~/.claude>/projects/<encoded cwd>/`
   and its `<encoded cwd>--claude-worktrees-*` siblings. A session that entered a
   worktree is refiled there, and `claude --resume <uuid>` run from the cwd still
   finds it, even after the worktree is removed.
   A name matches a transcript's current `custom-title` record exactly. It then
   launches `claude --resume <uuid> --name <original-name>` in a new split, so the
   session keeps its context and its address. A missing or ambiguous target exits 6.
   A target a running process already holds exits 7.

The new session launches in the caller's directory with interactive permissions
by default; pass `--perm-mode acceptEdits` to the launcher for hands-off editing.

## Configuration (env)

| Var | Default | Purpose |
|-----|---------|---------|
| `HANDOFF_REGISTER_TIMEOUT` | `20` | Seconds the launcher waits for the new `claude` process before reporting `LAUNCHED=timeout` |
| `HANDOFF_CLOSE_DELAY` | `2` | Seconds `close-pane.sh` waits after its Ctrl-Cs, so claude can exit before the pane closes |
| `HANDOFF_SETTLE_DELAY` | `1` | Seconds to let the new pane's shell settle before typing the launch line. Paired with a Ctrl-U buffer clear, this stops the split/focus transition's stray input from corrupting the command (e.g. `cd`→`dcd`). Raise it on a slow-starting shell. |

## Files

- `SKILL.md` — model-facing instructions.
- `scripts/spawn-pane.sh` — the iTerm2 launcher (guard, unique name, split, wait;
  prints `SESSION_ID=`). `--resume` reopens a closed pane's session instead.
- `scripts/close-pane.sh` — closes a pane by its `SESSION_ID`.

Tests: `tests/handoff/caliper-test_*.sh` (guards, name/arg validation,
launch-line construction, the `SESSION_ID` and close paths, and `--resume`
resolution against fixture transcripts). They use `--dry-run`
or a fake `osascript`, so they need no iTerm2 and run on CI.
