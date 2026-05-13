# stop-async-bomb

Minimal reproducer for a Claude Code bug: declaring a `Stop` hook with
`"async": true` in a plugin's `hooks.json` causes the `claude` native
binary to spawn `pgrep` thousands of times on session startup, walking
the entire system process table until `fork()` returns `EAGAIN` and
the process force-shuts-down with `Uncaught exception loop detected`.

Toggling `"async": false` makes the storm disappear completely.

## Headline numbers

Example numbers from a single run of `./compare-scenarios.sh`, same plugin in both rows; only the `async` flag varied:

| Scenario | Stop `async` | claude-binary `pgrep` calls | `pgrep -P` walks | Distinct PIDs scanned | `EAGAIN` errors in claude stderr | Exception loop | claude exit |
| --- | --- | --- | --- | --- | --- | --- | --- |
| A | `false` | **0** | 0 | 0 | 0 | 0 | 0 |
| B | `true`  | **2424** | 2424 | 764 | 4 | 1 | 137 |

`distinct PIDs scanned` ≈ the size of the host's process table at the
moment of the burst — the walk is system-wide, not scoped to claude's
own descendants.

## Reproducing claude's own error message

In scenario B, claude's stderr contains:

```
Uncaught exception (loop): Error: EAGAIN: resource temporarily unavailable, posix_spawn '/opt/homebrew/bin/pgrep' at node:child_process:667:35
Uncaught exception (loop): Error: EAGAIN: resource temporarily unavailable, posix_spawn '/opt/homebrew/bin/pgrep' at node:child_process:667:35
... (repeats) ...
Uncaught exception loop detected (10 in 5000ms) — forcing shutdown
```

Source location is Node's standard `child_process` module
(`node:child_process:667:35`, the `spawn`/`spawnSync` codepath).

## The minimal plugin (entire contents)

`plugin/.claude-plugin/plugin.json`:

```json
{
  "name": "stop-async-bomb",
  "version": "0.0.1",
  "description": "Minimal repro: one Stop hook with async:true triggers Claude Code's startup pgrep storm."
}
```

`plugin/hooks/hooks.json`:

```json
{
  "description": "Single Stop hook with async:true — sufficient on its own to trigger the bomb.",
  "hooks": {
    "Stop": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "bash ${CLAUDE_PLUGIN_ROOT}/hooks/stop.sh",
            "async": true,
            "timeout": 10
          }
        ]
      }
    ]
  }
}
```

`plugin/hooks/stop.sh`:

```bash
#!/usr/bin/env bash
echo '{}'
exit 0
```

That's it. The hook script's body is irrelevant — `exit 0` is enough.

## Prerequisites

- macOS 13+ (for `eslogger`; optional but useful — claude's own stderr
  alone is sufficient evidence).
- `jq` (`brew install jq`).
- Claude Code CLI on `PATH` (`claude --version`).
- `sudo` (for `eslogger` only).

## How to reproduce

> ⚠️ Run Activity Monitor so you can kill the runaway claude pprocess -- may be running with a process name corresponding to the version, i.e., `2.1.140`

Single command, fully automated, no VS Code required:

```
./compare-scenarios.sh
```

What it does:

1. Backs up `plugin/hooks/hooks.json` and restores on exit.
2. Runs scenario A (Stop sync) and scenario B (Stop async) back to
   back, with identical conditions otherwise.
3. For each scenario:
   - starts `sudo eslogger exec > <scenario>/eslog.ndjson`,
   - runs `claude --plugin-dir ./plugin -p 'hi'` with a 20 s hard
     timeout (the bomb crashes claude before then anyway),
   - stops eslogger,
   - tallies claude-binary `pgrep` counts and `EAGAIN` errors in
     claude stderr.
4. Prints a comparison table and writes it to
   `/tmp/stop-async-bomb-compare/summary.md`. Per-scenario raw
   artifacts (eslog NDJSON, claude stdout, claude stderr) live in
   `/tmp/stop-async-bomb-compare/{A,B}_*/`.

To reproduce just the bomb against the manifest as-is (no A control,
no async-flag rewrite):

```
./capture-cli.sh
```

Uses whatever `plugin/hooks/hooks.json` currently contains and writes
`/tmp/stop-async-bomb-report.md`.

### Cleanest signal: disable other plugins with hooks

Other plugins that register hooks may add noise. Recommended to
disable them for the test:

```
claude plugins list           # see what's enabled
claude plugins disable <id>   # for each user plugin with hooks
```

Stock plugins that have no hooks (e.g. `claude-md-management`,
`skill-creator`) can stay enabled — they don't affect the test.

## Suspected mechanism

Claude's stderr names the call site: `node:child_process:667:35`.

The pattern visible in eslogger:

- `pgrep -n claude` (find the newest claude process),
- `pgrep -P 0`, `pgrep -P 1`, then `pgrep -P <pid>` for hundreds of
  other PIDs — a recursive descent through the system process table.

This is consistent with a "find descendants of the async `Stop` hook
subprocess" sweep. The walk has no backoff on `EAGAIN`, so once
`fork()` starts failing it re-throws until the global "uncaught
exception loop" guard fires and force-shuts-down claude.

The bug requires only the `Stop` event with `async: true` — the hook
script body is irrelevant, and no other hooks need to be declared.

## Workaround for plugin authors

Do not declare any `Stop` hook with `"async": true` in a plugin
manifest until this is fixed.

## Artifacts produced by the harness

| Path | Contents |
| --- | --- |
| `/tmp/stop-async-bomb-compare/summary.md` | Markdown comparison table |
| `/tmp/stop-async-bomb-compare/A_stop_sync/eslog.ndjson` | eslogger capture, control |
| `/tmp/stop-async-bomb-compare/B_stop_async/eslog.ndjson` | eslogger capture, bomb |
| `/tmp/stop-async-bomb-compare/B_stop_async/claude.err` | claude stderr with EAGAIN exception loop |

`B_stop_async/claude.err` alone is sufficient evidence; the eslog adds
per-syscall ground truth.

## Tested environment

Reproduced on macOS 26.4.1 (Darwin 25.4.0), arm64, Claude Code CLI
2.1.140.
