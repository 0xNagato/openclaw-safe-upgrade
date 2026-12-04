#!/bin/bash
# Verified OpenClaw backup archive (openclaw backup create --verify) into an owner-only folder.
# Usage: backup.sh <label>     Log: $OSU_LOG
set -u
source "$(cd "$(dirname "$0")" && pwd)/common.sh"
LABEL="${1:-manual}"
mkdir -p "$OSU_BACKUPS" && chmod 700 "$OSU_BACKUPS"
log "start: verified backup '$LABEL' with $(openclaw --version 2>/dev/null | head -1) into $OSU_BACKUPS"
start=$(date +%s)
nice -n 19 openclaw backup create --output "$OSU_BACKUPS" --verify --json > "$OSU_WORK/backup-$LABEL.json" 2> "$OSU_WORK/backup-$LABEL.err" &
pid=$!
while kill -0 "$pid" 2>/dev/null; do
  sleep 30
  kill -0 "$pid" 2>/dev/null && log "step: backup '$LABEL' still running after $(( $(date +%s) - start ))s"
done
wait "$pid"; rc=$?
read -r archive verified < <(python3 -I -c '
import json, sys
raw = open(sys.argv[1]).read(); d, _ = json.JSONDecoder().raw_decode(raw[raw.find("{"):])
print(d.get("archivePath", ""), d.get("verified", ""))' "$OSU_WORK/backup-$LABEL.json" 2>/dev/null)
if [ "$rc" -eq 0 ] && [ -n "${archive:-}" ] && [ "${verified:-}" = "True" ]; then
  chmod 600 "$archive"
  echo "$archive" > "$OSU_WORK/last-backup.txt"
  log "ok: backup '$LABEL' written and verified in $(( $(date +%s) - start ))s: $archive ($(du -h "$archive" | cut -f1))"
  log "verdict: backup '$LABEL' complete"
else
  die "backup '$LABEL' exited $rc (verified=${verified:-?}): $(tail -3 "$OSU_WORK/backup-$LABEL.err" | tr '\n' ' ' | cut -c1-300)"
fi
