---
name: openclaw-safe-upgrade
description: Upgrade a Homebrew-installed OpenClaw (the openclaw-cli gateway and the OpenClaw Mac app) without losing data. Reads the release notes, takes a verified backup, rehearses the new version's Doctor migration on a restored copy inside a macOS sandbox, then runs a phased live upgrade with an offline snapshot and database checks. Use this whenever anyone wants to update, upgrade, reinstall or roll back OpenClaw, its gateway, CLI, Mac app or plugins, when a new OpenClaw release is out, when `brew upgrade` or `openclaw update` would touch OpenClaw, or when the openclaw-update-guard hook blocked a command.
---

# OpenClaw safe upgrade

OpenClaw keeps every agent's chats, memory and logins in SQLite (`<state>/state/openclaw.sqlite` plus one
`openclaw-agent.sqlite` per agent). A new release migrates those databases forward the first time its Doctor runs,
and the migration is one-way: reinstalling the old package does not undo it. A failed or surprising migration can
only be undone by restoring a backup, and a restore rolls back messaging state (WhatsApp may need relinking). So the
upgrade is proven on a copy first, and the live run is done in small phases that each end in a check.

The scripts log one readable line per step to `$OSU_LOG` (default `~/openclaw-upgrade/logs/upgrade.log`; follow it
with `tail -f`). Work files go to `$OSU_WORK` (default `~/openclaw-upgrade`), backups to `$OSU_BACKUPS` (default
`~/Backups/openclaw`, owner-only). All scripts are in `scripts/` next to this file.

## Rules

- Never update OpenClaw with `brew upgrade openclaw-cli`, `brew upgrade --cask openclaw`, `openclaw update`, a global
  npm/pnpm/bun install or the install script. The `openclaw-update-guard` hook blocks those; `live.sh upgrade` runs
  Homebrew itself, and only with a rehearsal permit for exactly the target version.
- A step that ends in FAIL stops the run. Report it with the log line; do not work around a failed gate.
- Ask the owner before the live phases (agents are offline for roughly 10 to 20 minutes), before any config change,
  and about every behaviour change found in the release notes or Doctor's output. Pick a time when nobody relies on
  the agents.
- Keep every backup, snapshot and the previous Homebrew keg until the owner has used the agents on the new version.
- The hook only sees commands Claude Code runs. The Mac app's Sparkle updater, the app's Update button and the
  owner's own terminal bypass it, so recommend turning off the app's automatic updates (Settings, Updates) and
  updating the app only in the `app` phase.

## Steps

If the daily check is installed (`install.sh --watch`), it may already have done steps 1, 3 and 4 for the target
version: look for `$OSU_WORK/permit-<version>.json` and the check's lines in `$OSU_LOG`. It deletes the rehearsal's
restored copy afterwards, so rerun `rehearse.sh` when step 4's `agentDir` check needs the copy.

1. **Preflight** (read-only): `bash scripts/preflight.sh`. It reports installed, target and app versions, Node,
   disk space, every database including custom `agentDir` ones, the LaunchAgents to pause (anything that can start the
   gateway or write the databases, found by reading each job's script), a queued Mac app install, and channel state.
2. **Release notes.** Read every release's notes between the installed and target versions
   (`CHANGELOG/<version>.md` in openclaw/openclaw; fetch from `main` too, because a release tag can lack the files of
   releases cut on another branch). Use a subagent for the bulk reading, then verify each claim that matters in the
   tagged source or docs yourself. List for the owner: breaking changes and required actions, database migrations,
   Claude CLI and provider behaviour, channel changes, Mac app and gateway compatibility, removed config keys.
3. **Backup**: `bash scripts/backup.sh pre-rehearsal` (verified archive; about 10 minutes for 15 GB).
4. **Rehearsal**: `bash scripts/rehearse.sh`. It fetches the target bottle without installing it, proves the
   sandbox (writes only inside the rehearsal folder, no network, no `launchctl`/`brew`/`osascript`), restores the
   backup with the target version, makes the copy self-contained, runs
   `doctor --fix --non-interactive --full-integrity-check`, and compares every table. PASS or REVIEW writes
   `$OSU_WORK/permit-<version>.json`. Explain every REVIEW item and Doctor notice to the owner (see Known patterns)
   and verify any custom `agentDir` agent still sees its sessions:
   `openclaw sessions --agent <id> --json` with the rehearsal's environment shows the database path it reads.
5. **Owner decisions.** Present the behaviour changes and the downtime window; wait for a clear yes.
6. **Live**, one phase at a time, reading each verdict line first:
   `bash scripts/live.sh plan`, then `quiesce`, `snapshot`, `upgrade`, `doctor`. Apply only the config changes the
   owner approved, with the new CLI: `openclaw config set <key> <value> --strict-json`. Then `start`, `app`, `resume`.
7. **Verify**: `bash scripts/e2e.sh main <other agents>` (one real turn each on a private session, no channel
   delivery); `bash scripts/search_backfill.sh`; `openclaw channels status --probe`; the cron job count against the
   count before, minus jobs the release retired; and diff `~/Library/LaunchAgents/ai.openclaw.gateway.plist` against
   `$OSU_WORK/launchagents-before/`.
8. **Report** what changed for the owner, what they must do (for example Full Disk Access for a new Node path), and
   where the backups are.

## Known patterns

Seen upgrading 2026.10.3 to 2026.12.1. Check whether each still applies to the versions at hand.

| Finding | Meaning | Action |
|---|---|---|
| Rehearsal Doctor: "could not complete maintenance", "Retained native directory ... does not resolve the selected OpenClaw host" | The copy still pointed at the live plugin folder | `rehearse.sh` clones plugin code in and rewrites operational paths; if it recurs, find the path with a column search of the copy's shared database |
| Rehearsal Doctor: "Spawn broker failed before readiness: EPERM ... mkdir '/tmp/oc-br-...'" | OpenClaw's spawn broker makes its socket folder at a fixed `/tmp/oc-br-*` path, not under `TMPDIR` | The sandbox profile in `rehearse.sh` allows exactly that prefix |
| "Gateway startup requires a running Tailscale backend" in the rehearsal | `gateway.tailscale.mode` is `serve`; the sandbox blocks Tailscale | Check `tailscale status` live and that Tailscale opens at login; otherwise the gateway waits for it after a reboot |
| `cron_jobs` lost rows | Per-agent `skill-collection-review` jobs retired with Skill Workshop proposals | Confirm no pending proposals or drafts were dropped |
| `device_auth_tokens`, `device_identities`, `gateway_origin_device_tokens` removed | Shared schema 29 moved client credentials to `<state>/client/credentials.sqlite` | Check that file passes `PRAGMA quick_check` |
| `session_transcript_fts*` lost rows live but not in the rehearsal | Agent schema 22 keeps only exactly-owned search rows. A restore rebuilds FTS, so a rehearsal cannot show it. The index state still marks the affected sessions clean, so the reconciler never picks them up; idle sessions stay unsearchable | Transcripts (`transcript_events`) must be unchanged. Run `search_backfill.sh` and report the count. Marking the sessions `needs_rebuild = 1` (gateway stopped) makes the state honest, but in 2026.12.1 a gateway restart does not rebuild them: startup maintenance only covers databases handed over by the startup migration, and a running gateway reconciles an agent database only when something reads a marked session (title, activity summary), resets it, or cold-archives it. Neither a session listing nor a new turn on another session starts it. Ask upstream for a supported reindex before promising search back |
| `sqlite_stat1` lost rows | Planner statistics shrink when indexes are removed | None |
| Heartbeat settings become ordinary automations | Duplicate suppression and no-route skipping are removed | Review delivery of migrated heartbeat jobs, especially ones that message people |
| Mid-run "uses schema version 24 ... run openclaw doctor --fix" | Printed before the agent migration step | Check final schema versions in the compare |
| A gateway starts while quiesced | Another job restarted it | `log show --predicate 'eventMessage CONTAINS "ai.openclaw.gateway"'` shows `initiated by launchctl[pid]<-...`; look up that pid's job in launchd's log and add it to the pause list |
| `brew` refuses: "You must brew unpin node" | openclaw-cli needs the latest node | `live.sh upgrade` unpins; Doctor and the gateway both use the new node |
| Gateway running right after the doctor phase | `doctor --fix` restarts and verifies the service itself | Expected |
| Doctor: "the installer would discard or change an operator setting" | The LaunchAgent carries operator env (`OPENCLAW_STATE_DIR` and so on); Doctor kept it | Do not run `gateway install --force` |
| New Mac app restarts the gateway once | It applies released LaunchAgent defaults (for example `ExitTimeOut` 20 to 330) | Diff the plist; only those keys should change |
| Agents stop using `~/.claude` hooks, plugins and CLAUDE.md | Since 2026.10.7 managed Claude CLI turns run restricted | Rebuild any agent feature that relied on Claude Code user hooks inside OpenClaw |
| Logs no longer in `/tmp/openclaw` | Logs moved to `<state>/logs/openclaw-YYYY-MM-DD.log` | Update log watchers |
| Quitting the Mac app would install an old version | Sparkle queued a download weeks ago | `live.sh quiesce` stops the helper and moves the download aside |
| "databases still open by: bun(...)" while the Mac app runs | The app's `openclaw-node-worker` keeps the shared database open for reading | `live.sh quiesce` quits the app first; a repair that changes only agent databases need only check those files |
| Configured `agentDir` has no database | The runtime keeps sessions and memory in the default `agents/<id>/agent` database; Doctor creates a small auth store at `agentDir` | Confirm with the sessions check in step 4 |

## Rollback

Read `docs/install/updating/rollback-and-recovery.md` for the release at hand first. With the gateway, the Mac app
and every paused job stopped: move the migrated state folder aside, restore the `state-clone-*` snapshot from
`live.sh snapshot` (or the verified archive with `openclaw backup restore <archive> --target <fresh folder>`), point
Homebrew back at the previous keg kept in `$(brew --cellar openclaw-cli)`, and run that version's `openclaw doctor`
before starting the gateway. Never combine a pre-upgrade config or shared database with post-upgrade agent databases.
Messaging channels with ratchet state (WhatsApp) may need relinking after a restore.

## Scripts

| Script | Writes | Purpose |
|---|---|---|
| `preflight.sh` | report only | Versions, Node, disk, databases, jobs to pause, queued app install, channels, permit |
| `backup.sh <label>` | backup archive | `openclaw backup create --verify` |
| `rehearse.sh [archive]` | rehearsal folder, permit | Sandboxed restore and Doctor run on a copy |
| `live.sh <phase>` | live install | plan, quiesce, snapshot, upgrade, doctor, start, app, resume |
| `e2e.sh [agents]` | test sessions | One real turn per agent |
| `search_backfill.sh` | nothing | Sessions still waiting for search rows |
| `watch_release.sh` | backup, rehearsal logs, permit | Daily check (`install.sh --watch`): prepares a new release up to the permit, then notifies; never installs |
| `baseline.py`, `inventory.py`, `scan_launch_agents.py`, `rewrite_copy_paths.py` | as named | Helpers the scripts call |
