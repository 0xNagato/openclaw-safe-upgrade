#!/usr/bin/env python3
"""Read-only baseline of every OpenClaw database, and comparison of two baselines.

Records per database: size, PRAGMA quick_check, schema version (user_version) and the row count of every table.
Databases are opened read-only. Readable lines go to $OSU_LOG.

  baseline.py --state DIR --config FILE --label NAME --out FILE.json
  baseline.py --compare BEFORE.json AFTER.json [--report FILE.json]

Compare verdicts: FAIL when a database is missing or fails integrity, or a core data table lost rows (transcripts,
memory chunks, session snapshots or session nodes); REVIEW for any other table that lost rows (an upgrade can retire
rows by design, but a person should read each one); PASS otherwise. Exit 1 on FAIL, 0 otherwise."""
import argparse, datetime, json, os, subprocess, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from inventory import databases  # noqa: E402

SQLITE = os.environ.get("OSU_SQLITE", "sqlite3")
LOG = os.environ.get("OSU_LOG", os.path.expanduser("~/openclaw-upgrade/logs/upgrade.log"))
CORE_TABLES = ("transcript_events", "memory_index_chunks", "session_entry_snapshots", "session_nodes")
DERIVED_TABLES = ("sqlite_stat1",)


def log(msg):
    line = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S ") + msg
    print(line, flush=True)
    os.makedirs(os.path.dirname(LOG), exist_ok=True)
    with open(LOG, "a") as f:
        f.write(line + "\n")


def q(db, sql, timeout=1800):
    r = subprocess.run([SQLITE, "-readonly", "-batch", "-noheader", "-separator", "\t", f"file:{db}?mode=ro", sql],
                       capture_output=True, text=True, timeout=timeout)
    if r.returncode != 0:
        raise RuntimeError(r.stderr.strip()[-300:])
    return r.stdout


def snapshot(state, config, label):
    out = {"label": label, "taken": datetime.datetime.now().isoformat(), "state": state, "dbs": {}}
    for name, db in databases(state, config).items():
        rec = {"path": db, "exists": os.path.exists(db)}
        if not rec["exists"]:
            log(f"check: {label}: {name} has no database at {db}")
            out["dbs"][name] = rec
            continue
        rec["bytes"] = os.path.getsize(db)
        try:
            rec["quick_check"] = q(db, "PRAGMA quick_check;").strip()
            rec["user_version"] = q(db, "PRAGMA user_version;").strip()
            tables = [t for t in q(db, "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name;").split("\n") if t]
            counts = {}
            for t in tables:
                try:
                    counts[t] = int(q(db, f'SELECT count(*) FROM "{t}";').strip())
                except Exception as e:  # virtual tables whose module is unavailable to this sqlite3
                    counts[t] = f"error: {str(e)[:80]}"
            rec["tables"] = counts
        except Exception as e:
            rec["error"] = str(e)
        out["dbs"][name] = rec
        ok = rec.get("quick_check") == "ok"
        log(f"{'ok' if ok else 'FAIL'}: {label}: {name} {rec['bytes'] / 1e6:.1f} MB, integrity "
            f"{str(rec.get('quick_check', rec.get('error')))[:60]}, schema {rec.get('user_version')}, "
            f"{len(rec.get('tables', {}))} tables")
    return out


def compare(a_path, b_path):
    a, b = json.load(open(a_path)), json.load(open(b_path))
    report = {"fail": [], "review": [], "derived": [], "schemas": {}}
    for name, ra in a["dbs"].items():
        if not ra.get("exists"):
            continue
        rb = b["dbs"].get(name)
        if not rb or not rb.get("exists"):
            report["fail"].append(f"{name}: database missing after the upgrade")
            continue
        if rb.get("quick_check") != "ok":
            report["fail"].append(f"{name}: integrity {rb.get('quick_check', rb.get('error'))}")
        report["schemas"][name] = f"{ra.get('user_version')} -> {rb.get('user_version')}"
        ta, tb = ra.get("tables", {}), rb.get("tables", {})
        for t, n in ta.items():
            m = tb.get(t)
            if not isinstance(n, int) or n == 0:
                continue
            if m is None:
                change = f"{name}.{t}: {n} rows -> table removed"
            elif isinstance(m, int) and m < n:
                change = f"{name}.{t}: {n} -> {m} rows"
            else:
                continue
            if t in CORE_TABLES:
                report["fail"].append(change)
            elif t in DERIVED_TABLES:
                report["derived"].append(change)
            else:
                report["review"].append(change)
    for line in report["fail"]:
        log(f"FAIL: compare: {line}")
    for line in report["review"]:
        log(f"check: compare (review): {line}")
    log(f"ok: compare: {len(report['derived'])} derived-statistics tables shrank (index statistics, harmless)")
    log(f"ok: compare: schema versions {sorted(set(report['schemas'].values()))}")
    verdict = "FAIL" if report["fail"] else ("REVIEW" if report["review"] else "PASS")
    report["verdict"] = verdict
    log(f"verdict: compare {verdict}: {len(report['fail'])} failures, {len(report['review'])} tables to review")
    return report


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--state"); ap.add_argument("--config"); ap.add_argument("--label"); ap.add_argument("--out")
    ap.add_argument("--compare", nargs=2); ap.add_argument("--report")
    a = ap.parse_args()
    if a.compare:
        report = compare(*a.compare)
        if a.report:
            json.dump(report, open(a.report, "w"), indent=1)
        return 1 if report["verdict"] == "FAIL" else 0
    log(f"start: baseline '{a.label}' of {a.state}")
    snap = snapshot(os.path.expanduser(a.state), os.path.expanduser(a.config), a.label)
    json.dump(snap, open(a.out, "w"), indent=1)
    bad = [n for n, r in snap["dbs"].items() if r.get("exists") and r.get("quick_check") != "ok"]
    log(f"verdict: baseline '{a.label}' saved to {a.out}; {len(snap['dbs'])} database slots, "
        f"{'all present databases pass integrity' if not bad else 'integrity problems in ' + ', '.join(bad)}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
