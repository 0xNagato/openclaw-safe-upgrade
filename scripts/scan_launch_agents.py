#!/usr/bin/env python3
"""Find user LaunchAgents that must be paused during an OpenClaw upgrade: any job whose plist or script can start or
restart the gateway, or runs OpenClaw commands that open the state databases (memory index, doctor, cron, ...).
Jobs whose only OpenClaw use is `openclaw message send` keep running: that needs the gateway and writes no database.
The gateway job (ai.openclaw.gateway) and the Mac app job (ai.openclaw.mac) are handled by live.sh itself.

Usage: scan_launch_agents.py [--dir ~/Library/LaunchAgents]
Output: TSV "label<TAB>plist<TAB>reason" for each job to pause."""
import argparse, glob, json, os, re, subprocess

SKIP = {"ai.openclaw.gateway", "ai.openclaw.mac"}
STARTS_GATEWAY = re.compile(r"gateway\s+(start|restart)|kickstart[^\n]*ai\.openclaw\.gateway|bootstrap[^\n]*ai\.openclaw\.gateway")
SUBCOMMAND = re.compile(r"openclaw[\"']?\s+([a-z][a-z-]*)", re.I)


def plist_json(path):
    r = subprocess.run(["plutil", "-convert", "json", "-o", "-", path], capture_output=True, text=True)
    return json.loads(r.stdout) if r.returncode == 0 else {}


def referenced_text(plist):
    args = plist.get("ProgramArguments") or []
    if plist.get("Program"):
        args = [plist["Program"]] + list(args)
    texts = [" ".join(str(a) for a in args)]
    for a in args:
        a = os.path.expanduser(str(a))
        if os.path.isfile(a) and os.path.getsize(a) < 2_000_000:
            try:
                with open(a, "rb") as f:
                    data = f.read()
                if b"\0" not in data[:4096]:
                    texts.append(data.decode("utf-8", "ignore"))
            except OSError:
                pass
    return "\n".join(texts)


def classify(text):
    if "openclaw" not in text.lower():
        return None
    if STARTS_GATEWAY.search(text):
        return "can start or restart the gateway"
    subs = {m.group(1).lower() for m in SUBCOMMAND.finditer(text)}
    subs.discard("gateway")
    if subs and subs <= {"message"}:
        return None
    return "runs openclaw " + (", ".join(sorted(subs)) if subs else "commands")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", default=os.path.expanduser("~/Library/LaunchAgents"))
    a = ap.parse_args()
    for path in sorted(glob.glob(os.path.join(a.dir, "*.plist"))):
        plist = plist_json(path)
        label = plist.get("Label") or os.path.basename(path)[:-6]
        if label in SKIP:
            continue
        reason = classify(referenced_text(plist))
        if reason:
            print(f"{label}\t{path}\t{reason}")


if __name__ == "__main__":
    main()
