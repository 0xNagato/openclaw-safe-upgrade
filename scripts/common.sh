#!/bin/bash
# Shared settings and helpers for the openclaw-safe-upgrade scripts. Source it; every path can be overridden.
OSU_STATE_DIR="${OPENCLAW_STATE_DIR:-$HOME/.openclaw}"
OSU_CONFIG="${OPENCLAW_CONFIG_PATH:-$OSU_STATE_DIR/openclaw.json}"
OSU_WORK="${OSU_WORK:-$HOME/openclaw-upgrade}"
OSU_BACKUPS="${OSU_BACKUPS:-$HOME/Backups/openclaw}"
OSU_LOG="${OSU_LOG:-$OSU_WORK/logs/upgrade.log}"
OSU_NODE="${OSU_NODE:-/opt/homebrew/opt/node/bin/node}"
if [ -z "${OSU_SQLITE:-}" ]; then
  if [ -x /opt/homebrew/opt/sqlite/bin/sqlite3 ]; then OSU_SQLITE=/opt/homebrew/opt/sqlite/bin/sqlite3; else OSU_SQLITE=sqlite3; fi
fi
OSU_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OSU_UID="$(id -u)"
export OSU_STATE_DIR OSU_CONFIG OSU_WORK OSU_BACKUPS OSU_LOG OSU_NODE OSU_SQLITE OSU_DIR

mkdir -p "$(dirname "$OSU_LOG")"
if [ -f "$OSU_LOG" ] && [ "$(wc -c < "$OSU_LOG")" -gt 5242880 ]; then mv "$OSU_LOG" "$OSU_LOG.1"; fi

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$OSU_LOG"; }
die() { log "FAIL: $*"; log "verdict: stopped; nothing after this step ran"; exit 1; }

osu_target_version() {
  HOMEBREW_NO_AUTO_UPDATE=1 brew info --json=v2 openclaw-cli 2>/dev/null \
    | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["formulae"][0]["versions"]["stable"])' 2>/dev/null
}
osu_installed_version() { openclaw --version 2>/dev/null | head -1 | sed -E 's/^OpenClaw ([0-9][0-9.]*).*/\1/'; }
osu_app_version() {
  /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' /Applications/OpenClaw.app/Contents/Info.plist 2>/dev/null
}
osu_gateway_running() { pgrep -f 'openclaw/dist/index.js gateway' >/dev/null; }

# Processes holding the shared or any agent database open, as "name(pid)" words.
osu_db_holders() {
  local paths
  paths=$(python3 -I "$OSU_DIR/inventory.py" --state "$OSU_STATE_DIR" --config "$OSU_CONFIG" --paths-only 2>/dev/null)
  [ -n "$paths" ] || return 0
  lsof -nP 2>/dev/null | awk 'NR>1{print $1"("$2")\t"$NF}' | python3 -I -c '
import sys
paths = set(sys.argv[1].split("\n"))
seen = set()
for line in sys.stdin:
    who, _, f = line.rstrip("\n").partition("\t")
    base = f[:-4] if f.endswith(("-wal", "-shm")) else f
    if base in paths and who not in seen:
        seen.add(who); print(who)
' "$paths" | tr '\n' ' '
}
