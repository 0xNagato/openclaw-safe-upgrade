#!/bin/bash
# Rehearse an OpenClaw upgrade on a restored copy, inside a macOS sandbox, before touching the live install.
#   1. Fetch the target openclaw-cli bottle (download only) and extract it.
#   2. Prove the sandbox: writes only inside the rehearsal folder (plus the /tmp/oc-br-* socket folders OpenClaw's
#      spawn broker creates at a fixed path); no network (internet or the live gateway port); no launchctl, brew,
#      osascript or the live openclaw launcher.
#   3. Restore the verified backup into a fresh folder with the TARGET version's `backup restore`.
#   4. Make the copy self-contained: clone the live plugin code in (backups omit node_modules), and rewrite the copy's
#      config and operational database paths so Doctor cannot follow them into the live folder.
#   5. Baseline, run `doctor --fix --non-interactive --full-integrity-check`, baseline again, compare.
#   6. On success write $OSU_WORK/permit-<version>.json, which live.sh requires before it will upgrade.
# Usage: rehearse.sh [backup-archive.tar.gz]   (default: the archive from the last backup.sh run)
# Env: OSU_TARGET to pin the version, OSU_PACKAGE_DIR to use an already extracted package (<dir>/bin/openclaw).
# Log: $OSU_LOG   Full command output: <rehearsal>/logs/
set -u
source "$(cd "$(dirname "$0")" && pwd)/common.sh"
ARCHIVE="${1:-$(cat "$OSU_WORK/last-backup.txt" 2>/dev/null)}"
[ -f "$ARCHIVE" ] || die "no backup archive given and none recorded; run backup.sh first"
case "$OSU_STATE_DIR" in "$HOME"/*) ;; *) die "the state folder must be under \$HOME for the rehearsal path rewrite" ;; esac
TARGET="${OSU_TARGET:-$(osu_target_version)}"
[ -n "$TARGET" ] || die "could not read the target version from Homebrew"
R="$OSU_WORK/rehearsal-$TARGET-$(date '+%Y%m%dT%H%M%S')"
mkdir -p "$R/home" "$R/tmp" "$R/logs" "$R/empty-state"
echo "$R" > "$OSU_WORK/last-rehearsal.txt"
log "start: rehearsal of OpenClaw $TARGET on a copy of $ARCHIVE in $R"

if [ -n "${OSU_PACKAGE_DIR:-}" ]; then
  PKG="$OSU_PACKAGE_DIR"
else
  HOMEBREW_NO_AUTO_UPDATE=1 nice -n 19 brew fetch openclaw-cli > "$R/logs/brew-fetch.out" 2>&1 || die "brew fetch failed: $(tail -2 "$R/logs/brew-fetch.out" | tr '\n' ' ')"
  bottle=$(HOMEBREW_NO_AUTO_UPDATE=1 brew --cache openclaw-cli)
  mkdir -p "$R/pkg" && tar -xzf "$bottle" -C "$R/pkg" || die "could not extract $bottle"
  PKG="$R/pkg/openclaw-cli/$TARGET"
fi
CLI="$PKG/bin/openclaw"
PKGVER=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$PKG/libexec/lib/node_modules/openclaw/package.json" 2>/dev/null)
[ -f "$CLI" ] && [ -n "$PKGVER" ] || die "no OpenClaw package at $PKG"
log "ok: package $PKGVER ready at $PKG (nothing installed)"

SB="$R/rehearsal.sb"
cat > "$SB" <<EOF
(version 1)
(allow default)
(deny network-outbound (remote ip))
(deny network-inbound (local ip))
(deny process-exec (literal "/bin/launchctl") (literal "/usr/bin/osascript") (literal "/opt/homebrew/bin/brew")
  (literal "/opt/homebrew/bin/openclaw") (literal "/usr/bin/open"))
(deny file-write*)
(allow file-write* (subpath "$R") (literal "/dev/null") (literal "/dev/zero") (literal "/dev/dtracehelper")
  (regex #"^/dev/tty") (regex #"^/dev/fd/") (regex #"^/private/tmp/oc-br-"))
EOF
fail=0
sandbox-exec -f "$SB" /bin/sh -c "echo x > '$R/tmp/inside.txt'" || { log "FAIL: sandbox blocks writes inside the rehearsal"; fail=1; }
sandbox-exec -f "$SB" /bin/sh -c "echo x > '$OSU_STATE_DIR/.osu-sandbox-test'" 2>/dev/null
[ -e "$OSU_STATE_DIR/.osu-sandbox-test" ] && { rm -f "$OSU_STATE_DIR/.osu-sandbox-test"; log "FAIL: sandbox can write the live state folder"; fail=1; }
code=$(sandbox-exec -f "$SB" /usr/bin/curl -s -m 5 -o /dev/null -w '%{http_code}' https://example.com 2>/dev/null)
[ "${code:-000}" = "000" ] || { log "FAIL: sandbox reaches the internet"; fail=1; }
code=$(sandbox-exec -f "$SB" /usr/bin/curl -s -m 3 -o /dev/null -w '%{http_code}' http://127.0.0.1:18789/ 2>/dev/null)
[ "${code:-000}" = "000" ] || { log "FAIL: sandbox reaches the live gateway port"; fail=1; }
sandbox-exec -f "$SB" /bin/launchctl list >/dev/null 2>&1 && { log "FAIL: sandbox can run launchctl"; fail=1; }
[ "$fail" -eq 0 ] || die "sandbox self-test failed; not running anything inside it"
log "ok: sandbox holds: writes only inside $R, no network, no service control"

in_sandbox() {
  local label="$1"; shift
  local start; start=$(date +%s)
  env -i PATH="$(dirname "$OSU_NODE"):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$R/home" TMPDIR="$R/tmp/" \
    OPENCLAW_STATE_DIR="$STATE" OPENCLAW_CONFIG_PATH="$CONFIG" OPENCLAW_NO_AUTO_UPDATE=1 NO_COLOR=1 LANG=en_US.UTF-8 \
    nice -n 19 sandbox-exec -f "$SB" "$OSU_NODE" "$CLI" "$@" > "$R/logs/$label.out" 2>&1 &
  local pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    sleep 30
    kill -0 "$pid" 2>/dev/null && log "step: rehearsal '$label' still running after $(( $(date +%s) - start ))s: $(tail -1 "$R/logs/$label.out" | cut -c1-120)"
  done
  wait "$pid"; local rc=$?
  log "$([ $rc -eq 0 ] && echo ok || echo check): rehearsal '$label' exited $rc after $(( $(date +%s) - start ))s"
  return $rc
}

STATE="$R/empty-state"; CONFIG="$R/empty-state/openclaw.json"
in_sandbox restore backup restore "$ARCHIVE" --target "$R/restore" || die "restore of the backup failed: $(tail -3 "$R/logs/restore.out" | tr '\n' ' ')"
P="$(find "$R/restore" -maxdepth 3 -type d -name posix -path '*/payload/*' | head -1)$HOME"
[ -d "$P" ] || die "restored archive has no payload for $HOME"
for item in "$P"/* "$P"/.[!.]*; do [ -e "$item" ] && mv "$item" "$R/home/"; done
STATE="$R/home/${OSU_STATE_DIR#"$HOME"/}"
CONFIG="$R/home/${OSU_CONFIG#"$HOME"/}"
[ -f "$CONFIG" ] || die "restored copy has no config at $CONFIG"
log "ok: backup restored and verified by $PKGVER; copy at $STATE"

for d in npm extensions; do
  if [ -d "$OSU_STATE_DIR/$d" ]; then rm -rf "${STATE:?}/$d"; cp -c -R -p "$OSU_STATE_DIR/$d" "$STATE/$d" || die "could not clone $d"; fi
done
log "ok: live plugin code cloned into the copy (live only read)"
python3 -I "$OSU_DIR/rewrite_copy_paths.py" --old-home "$HOME" --new-home "$R/home" --config "$CONFIG" --shared-db "$STATE/state/openclaw.sqlite" > "$R/logs/rewrite.out" 2>&1 \
  || die "path rewrite left live paths in the copy: $(tr '\n' ' ' < "$R/logs/rewrite.out" | cut -c1-300)"
log "ok: $(tail -1 "$R/logs/rewrite.out")"

python3 -I "$OSU_DIR/baseline.py" --state "$STATE" --config "$CONFIG" --label rehearsal-before --out "$R/baseline-before.json" > /dev/null || die "the restored copy fails integrity"
start=$(date +%s)
in_sandbox doctor doctor --fix --non-interactive --full-integrity-check; drc=$?
secs=$(( $(date +%s) - start ))
complete=$(grep -c 'Doctor complete' "$R/logs/doctor.out")
python3 -I "$OSU_DIR/baseline.py" --state "$STATE" --config "$CONFIG" --label rehearsal-after --out "$R/baseline-after.json" > /dev/null
python3 -I "$OSU_DIR/baseline.py" --compare "$R/baseline-before.json" "$R/baseline-after.json" --report "$R/compare.json" > /dev/null
verdict=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["verdict"])' "$R/compare.json" 2>/dev/null)
in_sandbox config-check config get meta; crc=$?
grep -q -i 'invalid config' "$R/logs/config-check.out" && crc=1
grep -E '^◇  ' "$R/logs/doctor.out" | sed -E 's/^◇  //; s/ ─+╮?$//' | sort | uniq -c | sort -rn > "$R/doctor-notices.txt"
log "check: Doctor exit $drc after ${secs}s, 'Doctor complete' printed $complete time(s), database compare $verdict, config after Doctor $([ $crc -eq 0 ] && echo valid || echo INVALID)"
log "check: Doctor notices to read before going live: $(head -12 "$R/doctor-notices.txt" | awk '{$1=""; print}' | tr '\n' ';' | cut -c1-400)"

if [ "$drc" -eq 0 ] && [ "$complete" -gt 0 ] && [ "$verdict" != "FAIL" ] && [ "$crc" -eq 0 ]; then
  python3 -I - "$OSU_WORK/permit-$PKGVER.json" "$PKGVER" "$ARCHIVE" "$R" "$secs" "$R/compare.json" <<'PY'
import datetime, json, sys
out, version, archive, rdir, secs, compare = sys.argv[1:7]
c = json.load(open(compare))
json.dump({"target": version, "archive": archive, "rehearsal": rdir, "doctor_seconds": int(secs),
           "compare_verdict": c["verdict"], "review": c["review"], "created": datetime.datetime.now().isoformat()},
          open(out, "w"), indent=1)
PY
  log "verdict: rehearsal PASSED for $PKGVER; permit written to $OSU_WORK/permit-$PKGVER.json; review items: $(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["review"]))' "$R/compare.json")"
else
  log "verdict: rehearsal did NOT pass; no permit written; read $R/logs/doctor.out and $R/compare.json"
  exit 1
fi
