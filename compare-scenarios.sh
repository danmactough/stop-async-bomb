#!/usr/bin/env bash
# A/B comparison: run the minimal repro plugin (one Stop hook) with the
# `async` flag set to false vs true, back to back. Confirms that
# Stop: async: true on its own is sufficient to trigger the claude
# startup pgrep storm.
#
# Per scenario captures eslog + claude stderr, tallies:
#   - claude-binary pgrep calls (from eslog)
#   - distinct PIDs scanned (proxy for system process-table walk)
#   - EAGAIN/posix_spawn errors in claude stderr
#   - "Uncaught exception loop detected" hits
#   - claude exit code
# and prints a side-by-side table.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="${SCRIPT_DIR}/plugin"
HOOKS_FILE="${PLUGIN_DIR}/hooks/hooks.json"
HOOKS_BACKUP="${HOOKS_FILE}.compare-backup"

OUT_DIR="${OUT_DIR:-/tmp/stop-async-bomb-compare}"
mkdir -p "$OUT_DIR"
SUMMARY="${OUT_DIR}/summary.md"

CLAUDE_TIMEOUT_SEC="${CLAUDE_TIMEOUT_SEC:-20}"

for cmd in jq claude python3 perl pgrep; do
  if ! command -v "$cmd" &>/dev/null; then
    echo "ERROR: '$cmd' not found in PATH." >&2
    exit 1
  fi
done
USE_ESLOGGER=1
if ! command -v eslogger &>/dev/null; then
  echo "(note) eslogger not available — running without kernel capture."
  USE_ESLOGGER=0
fi

# Resolve the real claude binary so we can exec it directly under perl
# setsid(), and so we can identify it later by its comm name (which is
# the binary basename, e.g. "2.1.140" — the CLI installer stores each
# version as a separately-named binary in ~/.local/share/claude/versions).
CLAUDE_REAL=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$(command -v claude)" 2>/dev/null)
CLAUDE_COMM=$(basename "$CLAUDE_REAL")
echo "Claude binary: $CLAUDE_REAL  (comm: $CLAUDE_COMM)"

cp "$HOOKS_FILE" "$HOOKS_BACKUP"
restore_hooks() {
  cp "$HOOKS_BACKUP" "$HOOKS_FILE"
  rm -f "$HOOKS_BACKUP"
}
trap restore_hooks EXIT

write_hooks() {
  # $1 = stop_async (true|false)
  local stop_async="$1"
  python3 - "$HOOKS_FILE" "$stop_async" <<'PY'
import json, sys
path, stop_async = sys.argv[1], sys.argv[2] == 'true'
manifest = {
  "description": f"Minimal repro — Stop async={stop_async}; no other hooks declared.",
  "hooks": {
    "Stop": [{"hooks": [{
      "type": "command",
      "command": "bash ${CLAUDE_PLUGIN_ROOT}/hooks/stop.sh",
      **({"async": True} if stop_async else {}),
      "timeout": 10,
    }]}],
  }
}
with open(path, 'w') as f:
  json.dump(manifest, f, indent=2)
  f.write('\n')
PY
}

run_scenario() {
  # $1 = label, $2 = stop_async
  local label="$1" stop_async="$2"

  local scen_dir="${OUT_DIR}/${label}"
  rm -rf "$scen_dir"; mkdir -p "$scen_dir"
  local eslog="${scen_dir}/eslog.ndjson"
  local cerr="${scen_dir}/claude.err"
  local cout="${scen_dir}/claude.out"

  echo
  echo "================================================================"
  echo "[$label]  Stop async=$stop_async"
  echo "================================================================"

  write_hooks "$stop_async"
  rm -f /tmp/stop-async-bomb.log

  local eslog_pid=""
  if [ "$USE_ESLOGGER" = "1" ]; then
    sudo bash -c "exec eslogger exec >'$eslog' 2>/dev/null" &
    eslog_pid=$!
    sleep 1
    ls / >/dev/null 2>&1
    ls / >/dev/null 2>&1
    sleep 1
    if [ ! -s "$eslog" ]; then
      echo "  (warn) eslogger produced 0 bytes; continuing without kernel capture for this scenario"
      sudo kill "$eslog_pid" 2>/dev/null || true
      eslog_pid=""
    fi
  fi

  echo "  → claude --plugin-dir <repro> -p 'hi' (timeout ${CLAUDE_TIMEOUT_SEC}s)"

  # Snapshot existing claudes (by basename of the claude binary) so the
  # post-mortem sweep can identify NEW ones without touching the user's
  # other interactive sessions.
  local pre_pids
  pre_pids=$(pgrep -x "$CLAUDE_COMM" 2>/dev/null | sort -u || true)

  # Launch claude via a perl wrapper that calls setsid() before exec —
  # makes it a session/process-group leader so `kill -- -PID` reaches the
  # whole tree regardless of bash job-control mode.
  perl -e 'use POSIX qw(setsid); setsid(); exec @ARGV or die "exec: $!"' \
    -- "$CLAUDE_REAL" --plugin-dir "$PLUGIN_DIR" -p 'hi' \
    </dev/null >"$cout" 2>"$cerr" &
  local claude_pid=$!

  kill_tree() {
    local sig="$1" root="$2" queue="$2" pids="$2" next children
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
    kill -"$sig" -- -"$root" 2>/dev/null || true
    for p in $(printf '%s\n' $pids | sort -un); do
      kill -"$sig" "$p" 2>/dev/null || true
    done
  }

  (
    sleep "$CLAUDE_TIMEOUT_SEC"
    if kill -0 "$claude_pid" 2>/dev/null; then
      kill_tree TERM "$claude_pid"
      sleep 2
      kill_tree KILL "$claude_pid"
    fi
  ) &
  local killer=$!
  wait "$claude_pid" 2>/dev/null
  local exit_code=$?
  kill "$killer" 2>/dev/null
  wait "$killer" 2>/dev/null

  # Final sweep:
  # (1) anything still carrying our --plugin-dir in its argv
  pkill -KILL -f "plugin-dir $PLUGIN_DIR" 2>/dev/null || true
  # (2) any new comm=$CLAUDE_COMM process that didn't exist before this scenario
  if [ -n "$CLAUDE_COMM" ]; then
    local post_pids new_pids
    post_pids=$(pgrep -x "$CLAUDE_COMM" 2>/dev/null | sort -u || true)
    new_pids=$(comm -23 <(printf '%s\n' "$post_pids") <(printf '%s\n' "$pre_pids"))
    for p in $new_pids; do
      kill -KILL "$p" 2>/dev/null || true
    done
  fi

  if [ -n "$eslog_pid" ]; then
    sudo kill "$eslog_pid" 2>/dev/null || true
    sleep 1
    sudo pkill -f 'eslogger exec' 2>/dev/null || true
  fi

  local total_events=0 claude_pgrep=0 walk_count=0 distinct_pids=0
  if [ -s "$eslog" ]; then
    total_events=$(wc -l <"$eslog" | tr -d ' ')
    claude_pgrep=$(jq -r '
      select(.event.exec.target.executable.path | endswith("/pgrep"))
      | select(.process.executable.path | test("/claude(/|$)"))
      | 1' "$eslog" 2>/dev/null | wc -l | tr -d ' ')
    walk_count=$(jq -r '
      select(.event.exec.target.executable.path | endswith("/pgrep"))
      | select(.event.exec.args[1]? == "-P")
      | 1' "$eslog" 2>/dev/null | wc -l | tr -d ' ')
    distinct_pids=$(jq -r '
      select(.event.exec.target.executable.path | endswith("/pgrep"))
      | select(.event.exec.args[1]? == "-P")
      | .event.exec.args[2]' "$eslog" 2>/dev/null | sort -u | wc -l | tr -d ' ')
  fi
  local eagain=0 exc_loop=0
  if [ -s "$cerr" ]; then
    eagain=$(grep -c "EAGAIN.*posix_spawn.*pgrep" "$cerr" 2>/dev/null || echo 0)
    exc_loop=$(grep -c "Uncaught exception loop detected" "$cerr" 2>/dev/null || echo 0)
  fi

  printf '  exit=%s  events=%s  claude_pgrep=%s  walks=%s  distinct_pids=%s  EAGAIN=%s  exc_loop=%s\n' \
    "$exit_code" "$total_events" "$claude_pgrep" "$walk_count" "$distinct_pids" "$eagain" "$exc_loop"

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$label" "$stop_async" \
    "$claude_pgrep" "$walk_count" "$distinct_pids" "$eagain" "$exc_loop" "$exit_code" \
    >> "${OUT_DIR}/rows.tsv"
}

if [ "$USE_ESLOGGER" = "1" ]; then
  echo "Need sudo for eslogger; prompting now…"
  sudo -v
fi

[ -x "${PLUGIN_DIR}/hooks/stop.sh" ] || chmod +x "${PLUGIN_DIR}/hooks/stop.sh" 2>/dev/null

: > "${OUT_DIR}/rows.tsv"

run_scenario A_stop_sync  false
run_scenario B_stop_async true

{
  echo "# Minimal repro — \`Stop\` hook \`async: true\` triggers startup pgrep storm"
  echo
  echo "Generated: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "Host: $(uname -a)"
  echo "Claude: $(command claude --version 2>/dev/null || echo unknown)"
  echo
  echo "Plugin used: \`${PLUGIN_DIR}\`"
  echo
  echo "Plugin hooks declared: **only \`Stop\`** (no SessionStart, no UserPromptSubmit, no SessionEnd)."
  echo "Hook script (\`stop.sh\`) is a no-op (\`echo '{}'; exit 0\`)."
  echo "Only the manifest's \`async\` flag changes between rows."
  echo
  echo "| Scenario | Stop async | claude-binary pgrep | pgrep -P walks | Distinct PIDs scanned | EAGAIN errors | Exception loop | claude exit |"
  echo "| --- | --- | --- | --- | --- | --- | --- | --- |"
  while IFS=$'\t' read -r label stop_async cp walks dp eagain exc_loop exit_code; do
    echo "| $label | $stop_async | $cp | $walks | $dp | $eagain | $exc_loop | $exit_code |"
  done < "${OUT_DIR}/rows.tsv"
  echo
  echo "## Artifacts"
  echo
  for d in "${OUT_DIR}"/*/; do
    [ -d "$d" ] || continue
    label=$(basename "$d")
    echo "- \`$d\` — eslog \`$(du -h "$d/eslog.ndjson" 2>/dev/null | awk '{print $1}')\`, claude.err \`$(wc -l <"$d/claude.err" 2>/dev/null | tr -d ' ')\` lines"
  done
} > "$SUMMARY"

echo
echo "================================================================"
echo "Summary: $SUMMARY"
cat "$SUMMARY"
