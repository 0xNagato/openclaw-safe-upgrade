#!/usr/bin/env python3
"""Point a restored OpenClaw copy at itself, so a rehearsal Doctor run never follows a path into the live install.

Rewrites, in the COPY only: every absolute path in the copy's config, and the operational path columns of the copy's
shared database (plugin install index, workspace registry, cron store keys, subagent and watcher stores, approvals
socket, config health). History, transcripts, receipts' payloads and full-text index content are left untouched:
Doctor does not follow them, and editing FTS content would corrupt the copy's search index.

Usage: rewrite_copy_paths.py --old-home ~ --new-home <rehearsal>/home --config <copy>/openclaw.json --shared-db <copy>/state/openclaw.sqlite"""
import argparse, json, os, re, subprocess, sys

SQLITE = os.environ.get("OSU_SQLITE", "sqlite3")
NAME_PATTERN = re.compile(r"(path|store_key|workspace|socket|_dir$|_root$)", re.I)
EXPLICIT = {("config_machine_state", "state_key"), ("config_machine_state", "value_json"), ("cron_jobs", "job_json"),
            ("cron_jobs", "state_json"), ("subagent_runs", "payload_json"), ("user_preferences", "value_json"),
            ("exec_approvals_config", "raw_json")}


def sql(db, statement, write=False):
    target = db if write else f"file:{db}?mode=ro"
    args = [SQLITE, "-batch", "-noheader", "-separator", "\t"] + ([] if write else ["-readonly"]) + [target]
    r = subprocess.run(args, input=statement, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(r.stderr.strip()[-300:])
    return r.stdout


def lit(s):
    return "'" + s.replace("'", "''") + "'"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--old-home", required=True); ap.add_argument("--new-home", required=True)
    ap.add_argument("--config", required=True); ap.add_argument("--shared-db", required=True)
    a = ap.parse_args()
    old_home, new_home = a.old_home.rstrip("/"), a.new_home.rstrip("/")
    pairs = [(f"{old_home}/{item}", f"{new_home}/{item}") for item in sorted(os.listdir(new_home))]

    raw = open(a.config).read()
    for old, new in pairs:
        raw = raw.replace(old + "/", new + "/").replace(old + '"', new + '"')
    json.loads(raw)
    open(a.config, "w").write(raw)
    left = sorted(set(p for p in re.findall(r'"(' + re.escape(old_home) + r'/[^"]*)"', raw)))
    print(f"config: rewritten; absolute paths still outside the copy: {left or 'none'}")

    tables = [t for t in sql(a.shared_db, "SELECT name FROM sqlite_master WHERE type='table' AND sql NOT LIKE 'CREATE VIRTUAL%';").split("\n")
              if t and "_fts" not in t]
    statements, columns = [], []
    for t in tables:
        for line in sql(a.shared_db, f'PRAGMA table_info("{t}");').split("\n"):
            if not line:
                continue
            _, col, typ = line.split("\t")[:3]
            if typ.upper() in ("INTEGER", "REAL", "BLOB"):
                continue
            if (t, col) in EXPLICIT or NAME_PATTERN.search(col):
                columns.append((t, col))
                for old, new in pairs:
                    statements.append(f'UPDATE "{t}" SET "{col}" = replace("{col}", {lit(old + "/")}, {lit(new + "/")}) '
                                      f'WHERE "{col}" LIKE {lit("%" + old + "/%")};')
    sql(a.shared_db, "BEGIN;\n" + "\n".join(statements) + "\nCOMMIT;\nPRAGMA wal_checkpoint(TRUNCATE);", write=True)
    remaining = 0
    for t, col in columns:
        for old, _ in pairs:
            remaining += int(sql(a.shared_db, f'SELECT count(*) FROM "{t}" WHERE "{col}" LIKE {lit("%" + old + "/%")};').strip() or 0)
    check = sql(a.shared_db, "PRAGMA quick_check;").strip()
    print(f"shared db: {len(columns)} operational columns rewritten; {remaining} rows still name the live folder; integrity {check}")
    return 0 if remaining == 0 and check == "ok" else 1


if __name__ == "__main__":
    sys.exit(main())
