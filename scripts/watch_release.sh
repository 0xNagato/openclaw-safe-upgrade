#!/bin/bash
# Daily check for a new OpenClaw release (run by the LaunchAgent that `install.sh --watch` adds).
# When Homebrew has a newer openclaw-cli than the one installed and no permit exists for it yet, it prepares the
# upgrade without installing anything: preflight, a verified backup (reused when one from the installed version is
# under 7 days old), and the sandboxed rehearsal, which writes the permit on a pass. Then it tells the owner by
# macOS notification. The live upgrade stays a manual, owner-approved step (SKILL.md step 6).
# Disk: refuses to start when free space would drop below OSU_MIN_FREE_GB (default 60) during the run; deletes its
# rehearsal's restored copy once the result is recorded; keeps only the newest OSU_KEEP_BACKUPS (default 2) backups
# that this check made itself and never touches any other backup.
# Skips while a live upgrade is in progress (live.sh quiesce until resume) or another check is running.
# Usage: watch_release.sh     Log: $OSU_LOG
set -u
source "$(cd "$(dirname "$0")" && pwd)/common.sh"
MIN_FREE_GB="${OSU_MIN_FREE_GB:-60}"
KEEP_BACKUPS="${OSU_KEEP_BACKUPS:-2}"
MADE="$OSU_WORK/watch-backups.tsv"
LOCK="$OSU_WORK/watch.lock"

notify() {
  local key="$1" msg="$2"
  [ -n "$key" ] && [ -f "$OSU_WORK/notified-$key" ] && return 0
  osascript -e 'on run argv' -e 'display notification (item 1 of argv) with title "OpenClaw update check" sound name "Glass"' -e 'end run' "$msg" >/dev/null 2>&1
  [ -n "$key" ] && date '+%Y-%m-%d %H:%M:%S' > "$OSU_WORK/notified-$key"
  log "check: told the owner: $msg"
}
free_gb() { df -g "$HOME" | awk 'NR==2{print $4}'; }
state_gb() { du -sg "$OSU_STATE_DIR" 2>/dev/null | cut -f1; }

mkdir -p "$OSU_WORK"
mkdir "$LOCK" 2>/dev/null || { log "check: daily release check skipped: another check is still running ($LOCK)"; exit 0; }
trap 'rmdir "$LOCK" 2>/dev/null' EXIT
if [ -f "$OSU_WORK/paused.txt" ]; then log "verdict: daily release check skipped: a live upgrade is in progress"; exit 0; fi
log "start: daily release check"

HOMEBREW_NO_INSTALL_CLEANUP=1 nice -n 19 brew update > "$OSU_WORK/brew-update.out" 2>&1 \
  || log "check: brew update failed ($(tail -1 "$OSU_WORK/brew-update.out" | cut -c1-120)); using the formula data already on disk"
installed=$(osu_installed_version); target=$(osu_target_version)
app=$(osu_app_version)
app_latest=$(HOMEBREW_NO_AUTO_UPDATE=1 brew info --json=v2 --cask openclaw 2>/dev/null | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["casks"][0]["version"].split(",")[0])' 2>/dev/null)
[ -n "$installed" ] && [ -n "$target" ] || { log "FAIL: could not read the installed (${installed:-?}) or available (${target:-?}) version"; exit 1; }
log "ok: CLI installed $installed, Homebrew has $target; Mac app ${app:-not installed}${app_latest:+, cask has $app_latest}"
if [ -n "$app" ] && [ -n "$app_latest" ] && [ "$app" != "$app_latest" ] && [ "$installed" = "$target" ]; then
  notify "app-$app_latest" "Mac app $app_latest is out (you have $app). Update it with the CLI, through the upgrade skill, not from the app."
fi
if [ "$installed" = "$target" ]; then log "verdict: OpenClaw is up to date; nothing to do"; exit 0; fi

permit="$OSU_WORK/permit-$target.json"
if [ -f "$permit" ]; then
  notify "ready-$target" "OpenClaw $target passed its rehearsal and is ready to install. Ask Claude Code to upgrade OpenClaw."
  log "verdict: $target already has a permit; waiting for the owner"; exit 0
fi
if [ -f "$OSU_WORK/notified-failed-$target" ]; then log "verdict: the rehearsal of $target failed earlier; not retrying (delete $OSU_WORK/notified-failed-$target to retry)"; exit 0; fi

s=$(state_gb); have=$(free_gb)
[ -n "$s" ] && [ -n "$have" ] || { log "FAIL: could not measure the state folder (${s:-?} GB) or free space (${have:-?} GB)"; exit 1; }
need=$(( 3 * s ))
if [ $(( have - need )) -lt "$MIN_FREE_GB" ]; then
  notify "disk-$target" "OpenClaw $target is out, but preparing it needs about $need GB and only $have GB is free (keeping $MIN_FREE_GB GB spare). Free some space."
  log "verdict: not enough disk to prepare $target ($have GB free, about $need GB needed, $MIN_FREE_GB GB kept spare)"; exit 1
fi
log "ok: $have GB free; preparing $target needs about $need GB"

bash "$OSU_DIR/preflight.sh" > /dev/null || { log "FAIL: preflight failed"; exit 1; }

archive=""
if [ -f "$MADE" ]; then
  IFS=$'\t' read -r last_archive last_version last_epoch < <(tail -1 "$MADE")
  if [ -f "${last_archive:-/nonexistent}" ] && [ "$last_version" = "$installed" ] && [ $(( $(date +%s) - last_epoch )) -lt 604800 ]; then
    archive="$last_archive"; log "ok: reusing this check's backup from $(date -r "$last_epoch" '+%Y-%m-%d %H:%M') (same installed version $installed)"
  fi
fi
if [ -z "$archive" ]; then
  bash "$OSU_DIR/backup.sh" "watch-$target" > /dev/null || { notify "" "Backup before rehearsing OpenClaw $target failed; the check retries tomorrow. See $OSU_LOG."; exit 1; }
  archive=$(cat "$OSU_WORK/last-backup.txt")
  printf '%s\t%s\t%s\n' "$archive" "$installed" "$(date +%s)" >> "$MADE"
  total=$(wc -l < "$MADE" | tr -d ' ')
  if [ "$total" -gt "$KEEP_BACKUPS" ]; then
    head -n $(( total - KEEP_BACKUPS )) "$MADE" | while IFS=$'\t' read -r old _ _; do
      case "$old" in "$OSU_BACKUPS"/*.tar.gz) [ -f "$old" ] && rm -f "$old" && log "ok: deleted an older backup this check made: $old" ;; esac
    done
    tail -n "$KEEP_BACKUPS" "$MADE" > "$MADE.tmp" && mv "$MADE.tmp" "$MADE"
  fi
fi

rm -f "$OSU_WORK/last-rehearsal.txt"
OSU_TARGET="$target" bash "$OSU_DIR/rehearse.sh" "$archive" > /dev/null; rrc=$?
R=$(cat "$OSU_WORK/last-rehearsal.txt" 2>/dev/null)
case "$R" in
  "$OSU_WORK"/rehearsal-*)
    rm -rf "${R:?}/home" "${R:?}/restore" "${R:?}/pkg" "${R:?}/empty-state" "${R:?}/tmp"
    log "ok: deleted the rehearsal's restored copy; logs, comparisons and notices kept in $R" ;;
esac
if [ "$rrc" -eq 0 ] && [ -f "$permit" ]; then
  notify "ready-$target" "OpenClaw $target passed its rehearsal and is ready to install. Ask Claude Code to upgrade OpenClaw."
  log "verdict: $target rehearsed and passed; permit $permit; the live upgrade waits for the owner"
else
  notify "failed-$target" "OpenClaw $target FAILED its rehearsal. Do not update. Details: $R/logs/doctor.out"
  log "verdict: $target did not pass the rehearsal; nothing installed; read $R/logs/doctor.out"; exit 1
fi
