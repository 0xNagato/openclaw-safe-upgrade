#!/bin/bash
# Install openclaw-safe-upgrade for Claude Code: link the skill into ~/.claude/skills and register the
# openclaw-update-guard PreToolUse hook in ~/.claude/settings.json (backed up first; existing hooks kept; idempotent).
# --watch also schedules scripts/watch_release.sh daily (LaunchAgent; OSU_WATCH_HOUR/OSU_WATCH_MINUTE, default 04:30).
# Usage: ./install.sh [--watch | --unwatch | --uninstall]      Log: ~/openclaw-upgrade/logs/install.log
set -u
REPO="$(cd "$(dirname "$0")" && pwd)"
SKILLS="$HOME/.claude/skills"
SETTINGS="$HOME/.claude/settings.json"
LOG="$HOME/openclaw-upgrade/logs/install.log"
mkdir -p "$(dirname "$LOG")" "$SKILLS"
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG"; }
HOOK_CMD="python3 -I $REPO/hooks/openclaw-update-guard.py"
MODE="${1:-install}"

WATCH_LABEL=local.openclaw-safe-upgrade.watch
WATCH_PLIST="$HOME/Library/LaunchAgents/$WATCH_LABEL.plist"
unwatch() {
  launchctl bootout "gui/$(id -u)/$WATCH_LABEL" 2>/dev/null
  [ -f "$WATCH_PLIST" ] && rm "$WATCH_PLIST" && log "ok: daily release check removed ($WATCH_LABEL)"
}

log "start: ${MODE#--} openclaw-safe-upgrade from $REPO"
if [ "$MODE" = "--watch" ]; then
  hour="${OSU_WATCH_HOUR:-4}"; minute="${OSU_WATCH_MINUTE:-30}"
  mkdir -p "$HOME/Library/LaunchAgents" "$HOME/openclaw-upgrade/logs"
  python3 -I - "$WATCH_PLIST" "$WATCH_LABEL" "$REPO/scripts/watch_release.sh" "$HOME/openclaw-upgrade/logs/watch-launchd.out" "$hour" "$minute" <<'PY' || { log "FAIL: could not write $WATCH_PLIST"; exit 1; }
import plistlib, sys
path, label, script, out, hour, minute = sys.argv[1:7]
with open(path, "wb") as f:
    plistlib.dump({"Label": label, "ProgramArguments": ["/bin/bash", script],
                   "StartCalendarInterval": {"Hour": int(hour), "Minute": int(minute)},
                   "EnvironmentVariables": {"PATH": "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/bin:/bin:/usr/sbin:/sbin"},
                   "ProcessType": "Background", "Nice": 19, "LowPriorityIO": True,
                   "StandardOutPath": out, "StandardErrorPath": out}, f)
PY
  plutil -lint "$WATCH_PLIST" > /dev/null || { log "FAIL: $WATCH_PLIST is not a valid plist"; exit 1; }
  launchctl bootout "gui/$(id -u)/$WATCH_LABEL" 2>/dev/null
  launchctl bootstrap "gui/$(id -u)" "$WATCH_PLIST" || { log "FAIL: launchctl could not load $WATCH_PLIST"; exit 1; }
  log "ok: daily release check scheduled at $(printf '%02d:%02d' "$hour" "$minute") local time ($WATCH_LABEL)"
  log "verdict: watch installed; follow it with: tail -f ~/openclaw-upgrade/logs/upgrade.log"
  exit 0
fi
if [ "$MODE" = "--unwatch" ]; then unwatch; log "verdict: unwatch done"; exit 0; fi
if [ "$MODE" = "--uninstall" ]; then
  unwatch
  [ -L "$SKILLS/openclaw-safe-upgrade" ] && rm "$SKILLS/openclaw-safe-upgrade" && log "ok: removed skill link"
else
  if [ -e "$SKILLS/openclaw-safe-upgrade" ] && [ ! -L "$SKILLS/openclaw-safe-upgrade" ]; then
    log "FAIL: $SKILLS/openclaw-safe-upgrade exists and is not a link; move it away first"; exit 1
  fi
  ln -sfn "$REPO" "$SKILLS/openclaw-safe-upgrade" && log "ok: skill linked at $SKILLS/openclaw-safe-upgrade"
fi

[ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
cp -p "$SETTINGS" "$SETTINGS.bak-openclaw-safe-upgrade-$(date '+%Y%m%dT%H%M%S')"
python3 -I - "$SETTINGS" "$HOOK_CMD" "$MODE" <<'PY' | while read -r line; do log "$line"; done
import json, sys
path, cmd, mode = sys.argv[1:4]
raw = open(path).read()
d = json.loads(raw) if raw.strip() else {}
pre = d.setdefault("hooks", {}).setdefault("PreToolUse", [])
present = any(h.get("command") == cmd for e in pre for h in e.get("hooks", []))
if mode == "--uninstall":
    for e in pre:
        e["hooks"] = [h for h in e.get("hooks", []) if h.get("command") != cmd]
    d["hooks"]["PreToolUse"] = [e for e in pre if e.get("hooks")]
    print("ok: hook removed" if present else "ok: hook was not registered")
elif present:
    print("ok: hook already registered")
else:
    pre.append({"matcher": "Bash", "hooks": [{"type": "command", "command": cmd, "timeout": 30}]})
    print("ok: hook registered for Bash in PreToolUse")
text = json.dumps(d, indent=2, ensure_ascii=False) + "\n"
json.loads(text)
open(path, "w").write(text)
PY
log "verdict: ${MODE#--} done; settings backup kept beside $SETTINGS"
