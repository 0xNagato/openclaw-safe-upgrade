#!/bin/bash
# One real turn per agent through the running gateway, on a private explicit session with no channel delivery.
# Checks the run finished and reports which provider and model answered.
# Usage: e2e.sh [agent ...]   (default: main)     Log: $OSU_LOG
set -u
source "$(cd "$(dirname "$0")" && pwd)/common.sh"
[ $# -gt 0 ] || set -- main
stamp=$(date '+%Y%m%dt%H%M%S'); fail=0
for agent in "$@"; do
  log "start: real $agent turn (session explicit:upgrade-check-$stamp)"
  start=$(date +%s)
  openclaw agent --agent "$agent" --session-key "agent:$agent:explicit:upgrade-check-$stamp" \
    --message "Upgrade check: reply with one short line confirming you are working." \
    --json --timeout 300 > "$OSU_WORK/e2e-$agent.json" 2> "$OSU_WORK/e2e-$agent.err"
  rc=$?
  summary=$(python3 -I -c '
import json, sys
raw = open(sys.argv[1]).read(); i = raw.find("{")
if i < 0: print(""); sys.exit()
d, _ = json.JSONDecoder().raw_decode(raw[i:]); found = {}
def walk(o):
    if isinstance(o, dict):
        for k, v in o.items():
            if k in ("provider", "model", "status", "text") and isinstance(v, str) and k not in found:
                found[k] = v.replace("\n", " ")[:140]
            walk(v)
    elif isinstance(o, list):
        for v in o: walk(v)
walk(d); print(" | ".join(f"{k}={found[k]}" for k in ("status", "provider", "model", "text") if k in found))' "$OSU_WORK/e2e-$agent.json")
  if [ "$rc" -eq 0 ] && echo "$summary" | grep -q 'text='; then
    log "ok: $agent answered in $(( $(date +%s) - start ))s: $summary"
  else
    log "FAIL: $agent turn exited $rc: ${summary:-no reply} $(tail -2 "$OSU_WORK/e2e-$agent.err" | tr '\n' ' ' | cut -c1-200)"; fail=1
  fi
done
[ "$fail" -eq 0 ] && log "verdict: every agent checked answered" || log "verdict: end-to-end check failed"
exit $fail
