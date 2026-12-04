# openclaw-safe-upgrade

A Claude Code skill and hook for upgrading a Homebrew-installed [OpenClaw](https://github.com/openclaw/openclaw)
(the `openclaw-cli` gateway and the OpenClaw Mac app) without losing agent data.

OpenClaw stores each agent's chats, memory and logins in SQLite, and a new release migrates those databases forward
the first time its Doctor runs. The migration is one-way, so this skill proves it on a copy first:

1. **Preflight**: versions, Node, disk, every database (including custom `agentDir`), and every LaunchAgent that can
   restart the gateway or write the databases, found by reading the job's script.
2. **Verified backup** with `openclaw backup create --verify`.
3. **Sandboxed rehearsal**: the target version restores the backup into a fresh folder, the copy is rewritten to point
   only at itself, and the new Doctor migrates it inside `sandbox-exec` with no network, no `launchctl` and writes
   limited to the rehearsal folder. Every table is compared before and after. A pass writes a permit.
4. **Phased live upgrade**: quiesce (pause watchdogs, cancel a stale queued Mac app install, quit the app, stop the
   gateway, prove no process holds a database), offline APFS snapshot, `brew upgrade` (refused without a permit for
   that exact version), Doctor, start, Mac app, resume.
5. **Checks**: real agent turns, channel probes, transcript search backfill, LaunchAgent diff.

The `openclaw-update-guard` hook blocks direct update commands in Claude Code (`brew upgrade openclaw-cli`,
`brew upgrade --cask openclaw`, a bare `brew upgrade` while OpenClaw is outdated, `openclaw update`, global npm/pnpm/bun
installs, the install script) and points Claude at the skill. Read-only commands stay allowed.

## Requirements

macOS with Homebrew, OpenClaw installed from the `openclaw-cli` formula (and optionally the `openclaw` cask),
`python3`, `sqlite3` (Homebrew's is preferred), and `sandbox-exec`.

## Install

```bash
git clone https://github.com/0xNagato/openclaw-safe-upgrade
cd openclaw-safe-upgrade && ./install.sh
```

`install.sh` links the folder into `~/.claude/skills/openclaw-safe-upgrade` and adds the hook to
`~/.claude/settings.json` (backed up first; existing hooks are kept). `./install.sh --uninstall` reverses both.

`./install.sh --watch` adds a daily check (a LaunchAgent at 04:30 local time, low CPU and disk priority). When Homebrew
has a newer `openclaw-cli`, it runs the preflight, a verified backup and the sandboxed rehearsal, then shows a macOS
notification: ready to install, or failed. It never installs anything. It stops with a warning when free disk would
drop below 60 GB, deletes each rehearsal's restored copy once the result is recorded, and keeps only the newest two
backups it made itself. `./install.sh --unwatch` removes it.

The hook only sees commands Claude Code runs. Turn off the Mac app's automatic updates (Settings, Updates) so the app
cannot update itself outside these checks.

## Use

Ask Claude Code to upgrade OpenClaw; the skill describes the steps. The scripts also run on their own:

```bash
bash scripts/preflight.sh
bash scripts/backup.sh pre-rehearsal
bash scripts/rehearse.sh
bash scripts/live.sh plan        # then quiesce, snapshot, upgrade, doctor, start, app, resume
bash scripts/e2e.sh main
tail -f ~/openclaw-upgrade/logs/upgrade.log
```

## Tests

```bash
python3 -m unittest discover -s tests -v
```

## License

MIT
