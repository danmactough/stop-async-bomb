#!/usr/bin/env bash
# One-shot CLI reproducer. No VS Code, no interactive prompts.
#
# What it does:
#   1. Starts `sudo eslogger exec` capturing every exec event system-wide
#      (best-effort — script proceeds even if eslogger doesn't write).
#   2. Runs `claude --plugin-dir <repro plugin> -p 'hi'` with a hard
#      timeout (since the bug crashes claude with an exception loop).
#   3. Stops eslogger.
#   4. Analyses both eslogger capture AND claude's own stderr (which
#      typically logs the EAGAIN/posix_spawn exception loop directly).
#   5. Writes a self-contained Markdown report to
#      /tmp/stop-async-bomb-report.md.

set -uo pipefail
# NB: not set -e — we want to keep going even if intermediate steps fail.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="${SCRIPT_DIR}/plugin"

OUT_DIR="${OUT_DIR:-/tmp}"
ESLOG="${OUT_DIR}/eslog.ndjson"
REPORT="${OUT_DIR}/stop-async-bomb-report.md"
HOOK_LOG="/tmp/stop-async-bomb.log"
CLAUDE_OUT="${OUT_DIR}/stop-async-bomb-claude.out"
CLAUDE_ERR="${OUT_DIR}/stop-async-bomb-claude.err"

CLAUDE_TIMEOUT_SEC="${CLAUDE_TIMEOUT_SEC:-30}"
USE_ESLOGGER="${USE_ESLOGGER:-1}"

for cmd in jq claude perl pgrep python3; do
  if ! command -v "$cmd" &>/dev/null; then
    echo "ERROR: '$cmd' not found in PATH." >&2
    exit 1
  fi
done
if ! command -v eslogger &>/dev/null; then
  echo "(note) eslogger not available — running without kernel capture."
  USE_ESLOGGER=0
fi

echo "==> Pre-flight"
echo "    plugin:        $PLUGIN_DIR"
echo "    eslog target:  $ESLOG  (capture: $( [ "$USE_ESLOGGER" = "1" ] && echo on || echo off ))"
echo "    report:        $REPORT"
echo "    claude binary: $(command -v claude)"
echo

# Clear previous run artifacts (eslog may be owned by root from prior run)
sudo rm -f "$ESLOG" 2>/dev/null || rm -f "$ESLOG" 2>/dev/null || true
rm -f "$HOOK_LOG" "$CLAUDE_OUT" "$CLAUDE_ERR"

ESLOG_PID=""
if [ "$USE_ESLOGGER" = "1" ]; then
  echo "==> Need sudo for eslogger; you may be prompted now."
  sudo -v

  echo "==> Starting eslogger in background"
  # Use stdbuf-equivalent via script(1) is overkill — just trust eslogger to flush.
  # Redirect both to the file because eslogger writes JSONL to stdout.
  sudo bash -c "exec eslogger exec >'$ESLOG' 2>/dev/null" &
  ESLOG_PID=$!

  # Verify eslogger is actually emitting events. We trigger a noisy exec
  # (ls /) and then check that the log grew. macOS sometimes denies ES
  # client without TCC permission — surface that early.
  sleep 1
  ls / >/dev/null 2>&1
  ls / >/dev/null 2>&1
  sleep 1
  if [ ! -s "$ESLOG" ]; then
    echo "(warn) eslogger did not produce any output after 2s — likely missing ES entitlement / TCC permission."
    echo "       Proceeding without kernel capture; claude stderr will still be analysed."
    sudo kill "$ESLOG_PID" 2>/dev/null || true
    ESLOG_PID=""
    USE_ESLOGGER=0
  else
    echo "    eslogger is producing output ($(wc -l <"$ESLOG" | tr -d ' ') events so far)"
  fi
fi

echo "==> Running claude -p with the repro plugin (timeout ${CLAUDE_TIMEOUT_SEC}s)"
echo "    (the bomb usually crashes claude with an 'Uncaught exception loop' before timeout)"

# Resolve claude's actual binary basename. The CLI install puts the binary
# at $HOME/.local/share/claude/versions/<VERSION> and PATH/claude is a
# symlink — so its `comm` (process name in `ps -o comm`, Activity Monitor,
# pgrep matching by default) is the literal version string, e.g. "2.1.140".
CLAUDE_REAL=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$(command -v claude)" 2>/dev/null)
CLAUDE_COMM=$(basename "$CLAUDE_REAL")

# Snapshot any claude-version-named processes already running so we don't
# accidentally signal user's other interactive claude sessions in the
# post-mortem sweep.
PRE_CLAUDE_PIDS=$(pgrep -x "$CLAUDE_COMM" 2>/dev/null | sort -u || true)

# Launch claude under a `perl` wrapper that calls setsid() before exec'ing.
# That makes the new process a session AND process-group leader (PGID == PID),
# so `kill -- -PGID` reliably reaches every descendant — independent of
# whatever bash job-control mode is in effect.
perl -e 'use POSIX qw(setsid); setsid(); exec @ARGV or die "exec: $!"' \
  -- "$CLAUDE_REAL" --plugin-dir "$PLUGIN_DIR" -p 'hi' \
  </dev/null >"$CLAUDE_OUT" 2>"$CLAUDE_ERR" &
CLAUDE_PID=$!

# Recursively collect every descendant of $1 via repeated `pgrep -P`.
# Prints a newline-separated, unique, sorted list of PIDs (including root).
collect_descendants() {
  local root="$1" queue="$1" pids="$1" next children
  while [ -n "$queue" ]; do
    next=""
    for p in $queue; do
      children=$(pgrep -P "$p" 2>/dev/null || true)
      if [ -n "$children" ]; then
        next="$next $children"
        pids="$pids $children"
      fi
    done
    queue=$next
  done
  printf '%s\n' $pids | sort -un
}

kill_claude_tree() {
  local sig="$1"
  # 1. Whole process group (claude is session leader thanks to setsid).
  kill -"$sig" -- -"$CLAUDE_PID" 2>/dev/null || true
  # 2. Descendant walk by PPID — catches any subprocess that escaped the
  #    original group via its own setsid()/setpgrp().
  local victims
  victims=$(collect_descendants "$CLAUDE_PID")
  for p in $victims; do
    kill -"$sig" "$p" 2>/dev/null || true
  done
}

# Post-mortem sweep: any process whose comm is the claude version AND that
# wasn't running before our test started → kill. Safe vs. user's other
# interactive claude sessions (already in the pre-snapshot).
sweep_orphans() {
  [ -z "$CLAUDE_COMM" ] && return
  local now_pids new_pids
  now_pids=$(pgrep -x "$CLAUDE_COMM" 2>/dev/null | sort -u || true)
  new_pids=$(comm -23 <(printf '%s\n' "$now_pids") <(printf '%s\n' "$PRE_CLAUDE_PIDS"))
  for p in $new_pids; do
    kill -KILL "$p" 2>/dev/null || true
  done
}

# Timer
(
  sleep "$CLAUDE_TIMEOUT_SEC"
  if kill -0 "$CLAUDE_PID" 2>/dev/null; then
    echo "(timeout) killing claude tree (pid=$CLAUDE_PID, pgid=$CLAUDE_PID, comm=$CLAUDE_COMM)" >&2
    kill_claude_tree TERM
    sleep 2
    kill_claude_tree KILL
  fi
) &
KILLER_PID=$!

wait "$CLAUDE_PID" 2>/dev/null
CLAUDE_EXIT=$?
kill "$KILLER_PID" 2>/dev/null
wait "$KILLER_PID" 2>/dev/null

# Final sweep — orphans reparented to launchd that no longer have a
# walkable parent chain. Two passes: plugin-dir cmdline match (broad),
# then version-name pre/post diff (narrow, kills nothing the user owned).
pkill -KILL -f "plugin-dir $PLUGIN_DIR" 2>/dev/null || true
sweep_orphans

echo "==> claude exited with status $CLAUDE_EXIT"

if [ -n "$ESLOG_PID" ]; then
  echo "==> Stopping eslogger"
  sudo kill "$ESLOG_PID" 2>/dev/null || true
  sleep 1
  sudo pkill -f 'eslogger exec' 2>/dev/null || true
fi

# ----- Analysis -----

if [ -s "$ESLOG" ]; then
  total_events=$(wc -l <"$ESLOG" | tr -d ' ')
  total_pgrep=$(jq -r 'select(.event.exec.target.executable.path | endswith("/pgrep")) | 1' "$ESLOG" 2>/dev/null | wc -l | tr -d ' ')
  # Match both layouts:
  #   • VS Code extension:  …/native-binary/claude
  #   • CLI install:        …/share/claude/versions/<ver>
  claude_pgrep=$(jq -r '
    select(.event.exec.target.executable.path | endswith("/pgrep"))
    | select(.process.executable.path | test("/claude(/|$)"))
    | 1' "$ESLOG" 2>/dev/null | wc -l | tr -d ' ')
  walk_count=$(jq -r '
    select(.event.exec.target.executable.path | endswith("/pgrep"))
    | select(.event.exec.args[1]? == "-P")
    | 1' "$ESLOG" 2>/dev/null | wc -l | tr -d ' ')
  distinct_pids=$(jq -r '
    select(.event.exec.target.executable.path | endswith("/pgrep"))
    | select(.event.exec.args[1]? == "-P")
    | .event.exec.args[2]' "$ESLOG" 2>/dev/null | sort -u | wc -l | tr -d ' ')
  burst_window=$(jq -r '
    select(.event.exec.target.executable.path | endswith("/pgrep"))
    | select(.process.executable.path | test("/claude(/|$)"))
    | .time' "$ESLOG" 2>/dev/null | awk 'NR==1{first=$0} {last=$0} END{
      if (first) { print first " → " last } else { print "(no claude-binary pgrep calls observed)" }
    }')
  top_spawners=$(jq -r '
    select(.event.exec.target.executable.path | endswith("/pgrep"))
    | .process.executable.path' "$ESLOG" 2>/dev/null | sort | uniq -c | sort -rn | head -5 | sed 's/^/  /')
else
  total_events="(no eslogger capture)"
  total_pgrep="-"
  claude_pgrep="-"
  walk_count="-"
  distinct_pids="-"
  burst_window="(no eslogger capture)"
  top_spawners="(no eslogger capture)"
fi

# Claude stderr analysis — works without eslogger
eagain_errors=$(grep -c "EAGAIN.*posix_spawn.*pgrep" "$CLAUDE_ERR" 2>/dev/null || echo 0)
exception_loop_detected=$(grep -c "Uncaught exception loop detected" "$CLAUDE_ERR" 2>/dev/null || echo 0)
first_eagain=$(grep -m1 "EAGAIN.*posix_spawn.*pgrep" "$CLAUDE_ERR" 2>/dev/null || echo "(none)")

if [ -f "$HOOK_LOG" ]; then
  hook_evidence="$(cat "$HOOK_LOG")"
else
  hook_evidence="(SessionEnd hook log not found — plugin may not have loaded, or claude crashed before SessionEnd fired)"
fi

claude_version_line=$(command claude --version 2>/dev/null || echo "(unknown)")

cat >"$REPORT" <<REPORT
# Claude Code — \`SessionEnd: async:true\` triggers startup pgrep storm / fork bomb

Generated: $(date -u +%Y-%m-%dT%H:%M:%SZ)
Host: $(uname -a)
Claude: ${claude_version_line}

## TL;DR

A Claude Code plugin that declares a single \`SessionEnd\` hook with
\`async: true\` causes the claude binary to spawn \`pgrep\` in a tight
loop on session startup. On systems with any \`fork()\` backpressure
this immediately escalates into an unrecoverable exception loop and
claude force-shuts-down with:

\`\`\`
Error: EAGAIN: resource temporarily unavailable, posix_spawn '/opt/homebrew/bin/pgrep' at node:child_process:667:35
Uncaught exception loop detected (10 in 5000ms) — forcing shutdown
\`\`\`

Toggling the hook to \`"async": false\` makes the storm disappear
completely.

This report was produced by a fully automated CLI reproducer. The repro
plugin contains a single no-op hook script (full contents below).

## Headline numbers (this run)

| Metric | Value |
| --- | --- |
| **EAGAIN exceptions in claude stderr** | **${eagain_errors}** |
| \"Uncaught exception loop detected\" in claude stderr | ${exception_loop_detected} |
| First EAGAIN line | \`${first_eagain}\` |
| claude exit status | ${CLAUDE_EXIT} |
| Total exec events in eslog (if captured) | ${total_events} |
| Total \`pgrep\` invocations | ${total_pgrep} |
| \`pgrep\` spawned **directly by claude binary** | **${claude_pgrep}** |
| \`pgrep -P\` walks | ${walk_count} |
| Distinct PIDs probed by \`pgrep -P\` | ${distinct_pids} |
| Time window of claude-binary pgrep burst | ${burst_window} |

The EAGAIN count alone proves the bug — claude's own runtime is naming
\`posix_spawn '/opt/homebrew/bin/pgrep' at node:child_process:667:35\`.

## The repro plugin in full

Plugin manifest (\`plugin/.claude-plugin/plugin.json\`):

\`\`\`json
$(cat "$PLUGIN_DIR/.claude-plugin/plugin.json")
\`\`\`

Hooks (\`plugin/hooks/hooks.json\`):

\`\`\`json
$(cat "$PLUGIN_DIR/hooks/hooks.json")
\`\`\`

Stop hook script (\`plugin/hooks/stop.sh\`):

\`\`\`bash
$(cat "$PLUGIN_DIR/hooks/stop.sh")
\`\`\`

## How this was captured

\`\`\`
sudo eslogger exec > $ESLOG &     # optional; report works without it
claude --plugin-dir <plugin> -p 'hi'
\`\`\`

(Plus a ${CLAUDE_TIMEOUT_SEC}s hard timeout, since the bug crashes claude
via its own \"Uncaught exception loop\" handler.)

## Claude stderr — first 60 lines

\`\`\`
$(head -60 "$CLAUDE_ERR" 2>/dev/null || echo "(empty)")
\`\`\`

## Top processes invoking pgrep (eslogger view, if captured)

\`\`\`
${top_spawners}
\`\`\`

(In eslogger's exec event, \`.process.executable.path\` is the forking
parent's binary. A value of \`.../claude\` means the spawn came directly
from the claude binary — not from any shell hook script.)

## A/B confirmation

Run \`./compare-scenarios.sh\` to see the bomb toggle on and off with
only the \`"async"\` flag changing. Reference numbers from one run:

| Stop \`async\` | claude-binary pgrep | Result |
| --- | --- | --- |
| \`false\` | 0 | clean |
| \`true\` | 2424 | bomb |

The hook script's contents are irrelevant — \`echo '{}'; exit 0\` is
sufficient.

## Raw artifacts

- Full eslogger NDJSON: \`${ESLOG}\` ($(du -h "$ESLOG" 2>/dev/null | awk '{print $1}' || echo "?"))
- Hook fire log:        \`${HOOK_LOG}\`
- Claude stdout:        \`${CLAUDE_OUT}\`
- Claude stderr:        \`${CLAUDE_ERR}\`

## Hook firing record (proof plugin loaded — empty if claude crashed first)

\`\`\`
${hook_evidence}
\`\`\`
REPORT

echo
echo "============================================================"
echo "Report: $REPORT"
echo "Eslog:  $ESLOG  ($(du -h "$ESLOG" 2>/dev/null | awk '{print $1}' || echo "?"))"
echo "Claude stderr: $CLAUDE_ERR"
echo "============================================================"
echo
echo "Headline: EAGAIN/posix_spawn errors in claude stderr = ${eagain_errors}"
echo "          Uncaught exception loop detected           = ${exception_loop_detected}"
echo "          claude exit status                         = ${CLAUDE_EXIT}"
if [ -s "$ESLOG" ]; then
  echo "          claude-binary pgrep calls (eslog)          = ${claude_pgrep}"
  echo "          pgrep -P walks                             = ${walk_count}"
  echo "          distinct PIDs scanned                      = ${distinct_pids}"
fi
