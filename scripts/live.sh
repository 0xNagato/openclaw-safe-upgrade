#!/bin/bash
# Live OpenClaw upgrade for Homebrew installs, one phase per call, so each phase is checked before the next.
# Follows docs/install/updating/update-methods.md ("Homebrew formula installs"): back up, stop the Gateway,
# brew upgrade, run `openclaw doctor --fix` before restarting.
#
#   plan      show what each phase will do (read-only)
#   quiesce   pause every job that can start the gateway or write the databases (from preflight's pause list),
#             cancel a queued Sparkle install of the Mac app, quit the app, stop the gateway, prove no process
#             holds a database open
#   snapshot  byte-for-byte APFS clone of the state folder plus an offline baseline (the exact pre-migration state)
#   upgrade   brew upgrade openclaw-cli; refuses without a rehearsal permit for exactly that version
#   doctor    doctor --fix --non-interactive --full-integrity-check (Doctor restarts the gateway itself when done),
#             then baseline and compare against the snapshot
#   start     start the gateway if needed; health, channels and cron checks
#   app       brew upgrade --cask --greedy openclaw and relaunch (the new app may refresh the LaunchAgent defaults
#             and restart the gateway once)
#   resume    resume the jobs quiesce paused
# Usage: live.sh <phase>     Log: $OSU_LOG
set -u
source "$(cd "$(dirname "$0")" && pwd)/common.sh"
PHASE="${1:-}"
PAUSED="$OSU_WORK/paused.txt"
running_gateway_pids() { pgrep -f 'openclaw/dist/index.js gateway' | tr '\n' ' '; }

case "$PHASE" in
plan)
  bash "$OSU_DIR/preflight.sh" > /dev/null
  target=$(osu_target_version)
  log "plan: quiesce pauses: $(cut -f1 "$OSU_WORK/pause-list.txt" | tr '\n' ' ')"
  log "plan: upgrade $(osu_installed_version) -> $target; permit: $([ -f "$OSU_WORK/permit-$target.json" ] && echo present || echo MISSING)"
  log "plan: Mac app $(osu_app_version) $(brew list --cask openclaw >/dev/null 2>&1 && echo '(Homebrew cask)' || echo '(not a cask; update it from the app)')"
  log "verdict: plan printed; nothing changed"
  ;;
quiesce)
  log "start: phase quiesce"
  [ -f "$OSU_WORK/pause-list.txt" ] || bash "$OSU_DIR/preflight.sh" > /dev/null
  touch "$PAUSED"
  while IFS=$'\t' read -r label plist reason; do
    [ -n "$label" ] || continue
    if launchctl print "gui/$OSU_UID/$label" >/dev/null 2>&1; then
      launchctl bootout "gui/$OSU_UID/$label" && printf '%s\t%s\n' "$label" "$plist" >> "$PAUSED" && log "ok: paused $label ($reason)"
    fi
  done < "$OSU_WORK/pause-list.txt"
  for pat in 'Sparkle.framework/Versions/B/Autoupdate ai.openclaw.mac' 'Sparkle.framework/Versions/B/Updater.app/Contents/MacOS/Updater /Applications/OpenClaw.app'; do
    pids=$(pgrep -f "$pat" | tr '\n' ' ')
    [ -n "$pids" ] && kill $pids && log "ok: stopped Sparkle helper waiting to install a queued app update (pids $pids)"
  done
  sleep 2
  pgrep -f 'Sparkle.framework/Versions/B/Autoupdate ai.openclaw.mac' >/dev/null && die "Sparkle installer still running; quitting the app would install its queued version"
  q="$HOME/Library/Caches/ai.openclaw.mac/org.sparkle-project.Sparkle/Installation"
  if [ -d "$q" ] && [ -n "$(ls -A "$q" 2>/dev/null)" ]; then
    mkdir -p "$OSU_WORK/sparkle-queued-install" && mv "$q"/* "$OSU_WORK/sparkle-queued-install/" && log "ok: moved Sparkle's queued download to $OSU_WORK/sparkle-queued-install"
  fi
  if pgrep -f '/Applications/OpenClaw.app/Contents/MacOS/OpenClaw' >/dev/null; then
    osascript -e 'tell application "OpenClaw" to quit' >/dev/null 2>&1
    for _ in $(seq 1 30); do pgrep -f '/Applications/OpenClaw.app/Contents/MacOS/OpenClaw' >/dev/null || break; sleep 1; done
    pgrep -f '/Applications/OpenClaw.app/Contents/MacOS/OpenClaw' >/dev/null && die "the Mac app did not quit"
    log "ok: Mac app quit"
  fi
  openclaw gateway stop --force >> "$OSU_WORK/gateway-stop.out" 2>&1
  log "check: gateway stop said: $(tail -1 "$OSU_WORK/gateway-stop.out" | cut -c1-160)"
  for _ in $(seq 1 30); do osu_gateway_running || break; sleep 1; done
  osu_gateway_running && die "gateway still running (pids $(running_gateway_pids))"
  holders=$(osu_db_holders); [ -z "$holders" ] || die "databases still open by: $holders"
  date +%s > "$OSU_WORK/quiesced-at"
  log "verdict: phase quiesce done; OpenClaw is offline and nothing holds a database"
  ;;
snapshot)
  log "start: phase snapshot"
  osu_gateway_running && die "gateway running; run quiesce first"
  holders=$(osu_db_holders); [ -z "$holders" ] || die "databases open by: $holders"
  mkdir -p "$OSU_BACKUPS" && chmod 700 "$OSU_BACKUPS"
  clone="$OSU_BACKUPS/state-clone-$(date '+%Y%m%dT%H%M%S')"
  cp -c -R -p "$OSU_STATE_DIR" "$clone" || die "APFS clone failed"
  chmod 700 "$clone"
  a=$(find "$OSU_STATE_DIR" -type f | wc -l | tr -d ' '); b=$(find "$clone" -type f | wc -l | tr -d ' ')
  [ "$a" = "$b" ] || die "clone has $b files, live has $a"
  mkdir -p "$OSU_WORK/launchagents-before" && cp -p "$HOME"/Library/LaunchAgents/ai.openclaw.*.plist "$OSU_WORK/launchagents-before/" 2>/dev/null
  python3 -I "$OSU_DIR/baseline.py" --state "$OSU_STATE_DIR" --config "$OSU_CONFIG" --label offline-before --out "$OSU_WORK/baseline-offline-before.json" > /dev/null || die "a database fails integrity before the upgrade"
  echo "$clone" > "$OSU_WORK/last-snapshot.txt"
  log "verdict: phase snapshot done: $clone ($b files) and an offline baseline"
  ;;
upgrade)
  log "start: phase upgrade"
  target=$(osu_target_version)
  permit="$OSU_WORK/permit-$target.json"
  [ -f "$permit" ] || die "no rehearsal permit for $target; run backup.sh and rehearse.sh first"
  [ -f "$OSU_WORK/last-snapshot.txt" ] && [ "$OSU_WORK/last-snapshot.txt" -nt "$OSU_WORK/quiesced-at" ] || die "no offline snapshot since the last quiesce; run snapshot"
  osu_gateway_running && die "gateway running; run quiesce first"
  holders=$(osu_db_holders); [ -z "$holders" ] || die "databases open by: $holders"
  if brew list --pinned 2>/dev/null | grep -qx node; then brew unpin node && log "check: unpinned node (Homebrew requires the latest node for openclaw-cli)"; fi
  HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_AUTO_UPDATE=1 nice -n 19 brew upgrade openclaw-cli > "$OSU_WORK/brew-upgrade.out" 2>&1 \
    || die "brew upgrade failed: $(tail -3 "$OSU_WORK/brew-upgrade.out" | tr '\n' ' ')"
  [ "$(osu_installed_version)" = "$target" ] || die "CLI reports $(osu_installed_version), expected $target"
  osu_gateway_running && die "a gateway started during the upgrade (pids $(running_gateway_pids))"
  log "verdict: phase upgrade done: CLI $target on node $("$OSU_NODE" -v); previous keg kept: $(ls /opt/homebrew/Cellar/openclaw-cli | tr '\n' ' ')"
  ;;
doctor)
  log "start: phase doctor (gateway stopped)"
  osu_gateway_running && die "gateway running; Doctor must run offline"
  start=$(date +%s)
  nice -n 19 openclaw doctor --fix --non-interactive --full-integrity-check > "$OSU_WORK/doctor-live.out" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do sleep 30; kill -0 "$pid" 2>/dev/null && log "step: doctor still running after $(( $(date +%s) - start ))s: $(tail -1 "$OSU_WORK/doctor-live.out" | cut -c1-120)"; done
  wait "$pid"; rc=$?
  [ "$rc" -eq 0 ] && grep -q 'Doctor complete' "$OSU_WORK/doctor-live.out" || die "doctor exited $rc without 'Doctor complete': $(tail -5 "$OSU_WORK/doctor-live.out" | tr '\n' ' ' | cut -c1-300)"
  log "ok: Doctor complete in $(( $(date +%s) - start ))s$(osu_gateway_running && echo '; Doctor restarted the gateway')"
  python3 -I "$OSU_DIR/baseline.py" --state "$OSU_STATE_DIR" --config "$OSU_CONFIG" --label after-doctor --out "$OSU_WORK/baseline-after-doctor.json" > /dev/null || die "a database fails integrity after Doctor"
  python3 -I "$OSU_DIR/baseline.py" --compare "$OSU_WORK/baseline-offline-before.json" "$OSU_WORK/baseline-after-doctor.json" --report "$OSU_WORK/compare-live.json" > /dev/null \
    || die "core data lost rows; restore $(cat "$OSU_WORK/last-snapshot.txt") with the previous version before going further"
  log "verdict: phase doctor done; compare $(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["verdict"])' "$OSU_WORK/compare-live.json"); read $OSU_WORK/compare-live.json review items"
  ;;
start)
  log "start: phase start"
  osu_gateway_running || { openclaw gateway start > "$OSU_WORK/gateway-start.out" 2>&1; log "check: gateway start said: $(tail -1 "$OSU_WORK/gateway-start.out" | cut -c1-160)"; }
  ok=0; for _ in $(seq 1 60); do openclaw health > "$OSU_WORK/health.out" 2>&1 && { ok=1; break; }; sleep 5; done
  [ "$ok" -eq 1 ] || die "gateway not healthy after 5 minutes: $(tail -3 "$OSU_WORK/health.out" | tr '\n' ' ')"
  log "ok: gateway healthy on $(openclaw gateway status --json 2>/dev/null | python3 -I -c 'import json,sys; raw=sys.stdin.read(); d,_=json.JSONDecoder().raw_decode(raw[raw.find("{"):]); print(d.get("gateway",{}).get("version","?"))' 2>/dev/null)"
  openclaw channels status --probe 2>/dev/null | grep -E '^- ' | cut -c1-160 | while read -r line; do log "check: channel $line"; done
  log "check: cron jobs listed: $(openclaw cron list --json 2>/dev/null | python3 -I -c 'import json,sys; raw=sys.stdin.read(); d,_=json.JSONDecoder().raw_decode(raw[raw.find("{"):]); j=d.get("jobs",d) if isinstance(d,dict) else d; print(len(j))' 2>/dev/null)"
  log "verdict: phase start done"
  ;;
app)
  log "start: phase app"
  if brew list --cask openclaw >/dev/null 2>&1; then
    HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_AUTO_UPDATE=1 nice -n 19 brew upgrade --cask --greedy openclaw > "$OSU_WORK/brew-cask.out" 2>&1 \
      || die "cask upgrade failed: $(tail -3 "$OSU_WORK/brew-cask.out" | tr '\n' ' ')"
    open -a /Applications/OpenClaw.app
    log "ok: Mac app $(osu_app_version) installed and relaunched"
    sleep 45
    ok=0; for _ in $(seq 1 24); do openclaw health > /dev/null 2>&1 && { ok=1; break; }; sleep 5; done
    [ "$ok" -eq 1 ] || die "gateway not healthy after the app relaunch"
    log "ok: gateway healthy after the app relaunch (the app may refresh LaunchAgent defaults and restart it once)"
  else
    log "check: the Mac app is not a Homebrew cask; update it from the app's Settings, Updates"
  fi
  log "verdict: phase app done"
  ;;
resume)
  log "start: phase resume"
  if [ -f "$PAUSED" ]; then
    while IFS=$'\t' read -r label plist; do
      [ -n "$label" ] || continue
      launchctl bootstrap "gui/$OSU_UID" "$plist" 2>/dev/null
      launchctl print "gui/$OSU_UID/$label" >/dev/null 2>&1 && log "ok: resumed $label" || log "FAIL: $label did not load from $plist"
    done < "$PAUSED"
    mv "$PAUSED" "$PAUSED.done-$(date '+%Y%m%dT%H%M%S')"
  fi
  log "verdict: phase resume done"
  ;;
*) echo "usage: live.sh plan|quiesce|snapshot|upgrade|doctor|start|app|resume"; exit 2 ;;
esac
