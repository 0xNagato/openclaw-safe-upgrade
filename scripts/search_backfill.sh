#!/bin/bash
# After an upgrade: per agent, how many sessions had transcript search rows before the migration and have none now,
# compared with the pre-migration copy Doctor saved beside each database. From agent schema 22, rows without exact
# ownership are dropped, and the reconciler skips sessions still marked clean, so idle sessions stay unsearchable
# (see SKILL.md, Known patterns). Read-only.
# Usage: search_backfill.sh      Log: $OSU_LOG
set -u
source "$(cd "$(dirname "$0")" && pwd)/common.sh"
log "start: transcript search backfill check"
python3 -I "$OSU_DIR/inventory.py" --state "$OSU_STATE_DIR" --config "$OSU_CONFIG" | grep $'\tyes$' | grep '^agent:' | while IFS=$'\t' read -r slot db _; do
  bak=$(ls -t "$db".pre-startup-migration-*.bak 2>/dev/null | head -1)
  [ -n "$bak" ] || continue
  n=$("$OSU_SQLITE" -readonly ":memory:" "ATTACH 'file:$bak?mode=ro' AS old; ATTACH 'file:$db?mode=ro' AS new;
    SELECT count(DISTINCT o.session_id) FROM old.session_transcript_fts_rows o
    WHERE EXISTS (SELECT 1 FROM new.session_transcript_index_state s WHERE s.session_id = o.session_id)
      AND NOT EXISTS (SELECT 1 FROM new.session_transcript_fts_rows n WHERE n.session_id = o.session_id);" 2>/dev/null)
  [ "${n:-0}" -gt 0 ] && log "check: ${slot#agent:}: $n sessions have no search rows (transcripts intact; rebuild needed)" || log "ok: ${slot#agent:}: search rows complete"
done
log "verdict: search backfill check done"
