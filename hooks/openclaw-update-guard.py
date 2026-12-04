#!/usr/bin/env python3
"""Claude Code PreToolUse hook for Bash: block commands that would update, reinstall or replace OpenClaw directly, so
every OpenClaw update goes through the openclaw-safe-upgrade skill (backup, sandboxed rehearsal, quiesce, snapshot,
upgrade, Doctor, checks).

Blocked: brew install/upgrade/reinstall of openclaw-cli or the openclaw cask; a bare `brew upgrade` while OpenClaw is
outdated (blocked too if that check fails); `openclaw update` except status, --dry-run and --help; global
npm/pnpm/yarn/bun installs of the openclaw package; the openclaw.ai install script.
Allowed: read-only commands (brew info, brew outdated, brew fetch, openclaw update status, any --dry-run), and the
skill's own scripts, which run Homebrew themselves after checking their rehearsal permit.

Exit 2 blocks the command and tells Claude why. Any other problem exits 0 (fail open)."""
import json, os, re, shlex, subprocess, sys

SKILL_DIR = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
OPERATORS = {"&&", "||", ";", "|", "&", "|&", ";;", "(", ")", "\n"}
SHELLS = {"bash", "sh", "zsh", "dash"}
OPENCLAW_PKG = re.compile(r"^(openclaw|openclaw-cli)(@.*)?$|/openclaw-cli$")
NPM_TOOLS = {"npm", "pnpm", "yarn", "bun", "npx", "bunx"}
INSTALL_VERBS = {"i", "install", "add", "update", "up", "upgrade"}


def tokenize(command):
    lex = shlex.shlex(command, posix=True, punctuation_chars=";&|()")
    lex.whitespace_split = True
    lex.commenters = "#"
    return list(lex)


def segments(command, depth=0):
    """Split a shell command into argv lists at operators; recurse into `sh -c '<script>'`."""
    try:
        tokens = tokenize(command.replace("\n", " ; "))
    except ValueError:
        tokens = command.split()
    current, out = [], []
    for tok in tokens + [";"]:
        if tok in OPERATORS or set(tok) <= set(";&|()") and tok:
            if current:
                out.append(current)
            current = []
        else:
            current.append(tok)
    expanded = []
    for argv in out:
        argv = strip_wrappers(argv)
        if argv and os.path.basename(argv[0]) in SHELLS and depth < 3:
            for i, a in enumerate(argv[1:], 1):
                if a == "-c" or (a.startswith("-") and "c" in a and not a.startswith("--")):
                    if i + 1 < len(argv):
                        expanded.extend(segments(argv[i + 1], depth + 1))
                    break
            else:
                expanded.append(argv)
        elif argv:
            expanded.append(argv)
    return expanded


def strip_wrappers(argv):
    i = 0
    while i < len(argv):
        a = argv[i]
        name = os.path.basename(a)
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", a):
            i += 1
        elif name in ("sudo", "env", "nohup", "time", "command", "exec", "caffeinate", "arch", "doas"):
            i += 1
            while i < len(argv) and (argv[i].startswith("-") or re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", argv[i])):
                takes_value = argv[i] in ("-u", "-g", "-C", "-D", "-S")
                i += 2 if takes_value else 1
        elif name == "nice":
            i += 1
            if i < len(argv) and argv[i] == "-n":
                i += 2
            elif i < len(argv) and re.match(r"^-\d+$", argv[i]):
                i += 1
        else:
            break
    return argv[i:]


def brew_outdated_openclaw(greedy):
    """Return (outdated?, error). Uses Homebrew's local metadata only."""
    cmd = ["brew", "outdated", "--json=v2"] + (["--greedy"] if greedy else [])
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=25,
                           env=dict(os.environ, HOMEBREW_NO_AUTO_UPDATE="1"))
        d = json.loads(r.stdout or "{}")
    except Exception as e:  # noqa: BLE001
        return None, str(e)[:120]
    names = {f.get("name") for f in d.get("formulae", [])} | {c.get("name") for c in d.get("casks", [])}
    return bool(names & {"openclaw-cli", "openclaw"}), None


def check_argv(argv, outdated=brew_outdated_openclaw):
    """Return a reason string when argv updates OpenClaw directly, else None."""
    prog = os.path.basename(argv[0])
    args = argv[1:]
    dry = any(a in ("--dry-run", "-n") for a in args)
    if prog == "brew" and args:
        sub = next((a for a in args if not a.startswith("-")), "")
        if sub in ("install", "upgrade", "reinstall"):
            names = [a for a in args[args.index(sub) + 1:] if not a.startswith("-")]
            if any(OPENCLAW_PKG.search(n) for n in names) and not dry:
                return f"`brew {sub}` of OpenClaw"
            if sub == "upgrade" and not names and not dry:
                is_outdated, err = outdated("--greedy" in args or "--greedy-auto-updates" in args)
                if err:
                    return f"bare `brew upgrade` (could not confirm OpenClaw is up to date: {err})"
                if is_outdated:
                    return "bare `brew upgrade` while OpenClaw is outdated (it would upgrade OpenClaw too)"
    elif prog == "openclaw" and args and args[0] == "update":
        rest = args[1:]
        if not (dry or "--help" in rest or "-h" in rest or (rest and rest[0] == "status")):
            return "`openclaw update`"
    elif prog in NPM_TOOLS:
        global_flag = any(a in ("-g", "--global", "global") for a in args)
        verb = any(a in INSTALL_VERBS for a in args)
        if global_flag and verb and any(OPENCLAW_PKG.search(a) for a in args if not a.startswith("-")) and not dry:
            return f"a global {prog} install of the openclaw package"
    elif prog in ("curl", "wget") and any("openclaw.ai/install" in a for a in args):
        return "the openclaw.ai install script"
    return None


def check_command(command, outdated=brew_outdated_openclaw):
    for argv in segments(command):
        reason = check_argv(argv, outdated)
        if reason:
            return reason
    return None


def main():
    try:
        payload = json.load(sys.stdin)
    except Exception:  # noqa: BLE001
        sys.exit(0)
    if payload.get("tool_name") != "Bash":
        sys.exit(0)
    command = (payload.get("tool_input") or {}).get("command") or ""
    if "openclaw" not in command.lower() and not re.search(r"\bbrew\b[^\n]*\bupgrade\b", command):
        sys.exit(0)
    try:
        reason = check_command(command)
    except Exception:  # noqa: BLE001
        sys.exit(0)
    if reason:
        print(
            f"Blocked: this command runs {reason}. OpenClaw updates must go through the openclaw-safe-upgrade skill "
            f"(verified backup, sandboxed rehearsal of the new version's Doctor on a restored copy, quiesce of every job "
            f"that can restart the gateway, offline snapshot, upgrade, Doctor, checks). Load the skill "
            f"(Skill tool: openclaw-safe-upgrade, files in {SKILL_DIR}) and start with scripts/preflight.sh. "
            f"Read-only checks stay allowed: brew info, brew outdated, brew fetch, openclaw update status, --dry-run.",
            file=sys.stderr,
        )
        sys.exit(2)
    sys.exit(0)


if __name__ == "__main__":
    main()
