#!/bin/bash
# Read-only preflight for an OpenClaw upgrade: versions, Node, disk, every database (including custom agentDir),
# jobs that must be paused, a queued Mac app install, channel state, and any upgrade permit already earned.
# Writes $OSU_WORK/preflight.txt and $OSU_WORK/pause-list.txt.  Log: $OSU_LOG (default ~/openclaw-upgrade/logs/upgrade.log)
set -u
source "$(cd "$(dirname "$0")" && pwd)/common.sh"
OUT="$OSU_WORK/preflight.txt"
: > "$OUT"
say() { log "$*"; echo "$*" >> "$OUT"; }

log "start: preflight (read-only)"
installed=$(osu_installed_version); target=$(osu_target_version); app=$(osu_app_version)
say "ok: installed CLI ${installed:-not found}; Homebrew stable ${target:-unknown}; Mac app ${app:-not installed}"
[ -n "$target" ] && [ "$installed" = "$target" ] && say "check: the CLI is already at Homebrew's stable version"
HOMEBREW_NO_AUTO_UPDATE=1 brew list --cask openclaw >/dev/null 2>&1 && say "ok: the Mac app is managed by the Homebrew cask 'openclaw'"
say "ok: gateway node $("$OSU_NODE" -v 2>/dev/null) at $(readlink -f "$OSU_NODE" 2>/dev/null); shell node $(node -v 2>/dev/null)"
pinned=$(brew list --pinned 2>/dev/null | tr '\n' ' ')
[ -n "$pinned" ] && say "check: pinned formulae: $pinned (Homebrew refuses openclaw-cli while node is pinned)"
free=$(df -g "$HOME" | awk 'NR==2{print $4}'); size=$(du -sg "$OSU_STATE_DIR" 2>/dev/null | cut -f1)
say "ok: state folder ${size:-?} GB, ${free:-?} GB free (a rehearsal needs about 3x the state size)"

python3 -I "$OSU_DIR/inventory.py" --state "$OSU_STATE_DIR" --config "$OSU_CONFIG" > "$OSU_WORK/inventory.tsv"
n=$(grep -c $'\tyes$' "$OSU_WORK/inventory.tsv"); missing=$(grep $'\tno$' "$OSU_WORK/inventory.tsv" | cut -f1 | tr '\n' ' ')
say "ok: $n databases found${missing:+; configured agentDir without a database: $missing(the runtime may use the default agents/<id>/agent database; the rehearsal shows which)}"

python3 -I "$OSU_DIR/scan_launch_agents.py" > "$OSU_WORK/pause-list.txt"
if [ -s "$OSU_WORK/pause-list.txt" ]; then
  while IFS=$'\t' read -r label _ reason; do say "check: will pause $label during the upgrade ($reason)"; done < "$OSU_WORK/pause-list.txt"
else
  say "ok: no other LaunchAgent can start the gateway or write the databases"
fi

q="$HOME/Library/Caches/ai.openclaw.mac/org.sparkle-project.Sparkle/Installation"
if [ -d "$q" ] && [ -n "$(ls -A "$q" 2>/dev/null)" ]; then
  v=$(find "$q" -name Info.plist -path '*OpenClaw.app/Contents/*' -exec /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' {} \; 2>/dev/null | head -1)
  say "check: the Mac app has a queued Sparkle install (${v:-unknown version}) that runs when the app quits; quiesce cancels it"
fi
pgrep -f 'Sparkle.framework/Versions/B/Autoupdate ai.openclaw.mac' >/dev/null && say "check: Sparkle's installer is waiting for the Mac app to quit"

if osu_gateway_running; then say "ok: gateway running"; else say "check: gateway not running"; fi
openclaw channels status 2>/dev/null | grep -E '^- ' | cut -c1-160 | while read -r line; do say "ok: channel $line"; done

if [ -n "$target" ] && [ -f "$OSU_WORK/permit-$target.json" ]; then
  say "ok: an upgrade permit for $target exists: $OSU_WORK/permit-$target.json"
else
  say "check: no upgrade permit for ${target:-the target} yet; run backup.sh and rehearse.sh first"
fi
log "verdict: preflight written to $OUT"
