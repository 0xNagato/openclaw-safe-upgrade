#!/usr/bin/env python3
"""List every OpenClaw SQLite database a state folder uses: the shared database, each agent database in the default
layout (<state>/agents/<id>/agent/openclaw-agent.sqlite) and each configured custom agentDir.

Usage: inventory.py --state ~/.openclaw --config ~/.openclaw/openclaw.json [--paths-only]
Output: TSV "slot<TAB>path<TAB>exists", or one existing path per line with --paths-only."""
import argparse, glob, json, os


def databases(state, config):
    dbs = {"shared": os.path.join(state, "state", "openclaw.sqlite")}
    for path in sorted(glob.glob(os.path.join(state, "agents", "*", "agent", "openclaw-agent.sqlite"))):
        dbs["agent:" + path.split(os.sep)[-3]] = path
    try:
        entries = json.load(open(config)).get("agents", {}).get("entries", {})
    except (OSError, ValueError):
        entries = {}
    for agent, entry in entries.items():
        agent_dir = entry.get("agentDir") if isinstance(entry, dict) else None
        if agent_dir:
            path = os.path.join(os.path.expanduser(agent_dir), "openclaw-agent.sqlite")
            if path not in dbs.values():
                dbs["agentDir:" + agent] = path
    return dbs


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--state", required=True)
    ap.add_argument("--config", required=True)
    ap.add_argument("--paths-only", action="store_true")
    a = ap.parse_args()
    for slot, path in databases(os.path.expanduser(a.state), os.path.expanduser(a.config)).items():
        exists = os.path.exists(path)
        if a.paths_only:
            if exists:
                print(path)
        else:
            print(f"{slot}\t{path}\t{'yes' if exists else 'no'}")


if __name__ == "__main__":
    main()
