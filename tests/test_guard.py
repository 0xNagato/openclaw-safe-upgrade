"""Tests for hooks/openclaw-update-guard.py. Run: python3 -m unittest discover -s tests -v"""
import importlib.util, json, os, subprocess, sys, unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HOOK = os.path.join(ROOT, "hooks", "openclaw-update-guard.py")
spec = importlib.util.spec_from_file_location("guard", HOOK)
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)


def not_outdated(_greedy):
    return False, None


def outdated(_greedy):
    return True, None


def broken(_greedy):
    return None, "brew not found"


BLOCKED = [
    "brew upgrade openclaw-cli",
    "HOMEBREW_NO_INSTALL_CLEANUP=1 brew upgrade openclaw-cli",
    "nice -n 19 brew upgrade openclaw-cli",
    "/opt/homebrew/bin/brew reinstall openclaw-cli",
    "brew upgrade --cask --greedy openclaw",
    "brew install openclaw-cli",
    "brew install --cask openclaw",
    "cd /tmp && brew upgrade openclaw-cli && openclaw gateway restart",
    "bash -c 'brew upgrade openclaw-cli'",
    "sudo -u someone brew upgrade openclaw-cli",
    "openclaw update",
    "openclaw update --tag 2026.12.2",
    "openclaw update repair",
    "env OPENCLAW_NO_AUTO_UPDATE=0 openclaw update --yes",
    "npm i -g openclaw@latest",
    "pnpm add -g openclaw",
    "bun add --global openclaw",
    "yarn global add openclaw",
    "curl -fsSL https://openclaw.ai/install.sh | bash",
]

ALLOWED = [
    "brew info openclaw-cli",
    "brew outdated openclaw-cli",
    "brew fetch openclaw-cli",
    "brew upgrade --dry-run openclaw-cli",
    "brew upgrade node",
    "openclaw update status --json",
    "openclaw update --dry-run",
    "openclaw update --help",
    "openclaw doctor --fix --non-interactive",
    "openclaw gateway restart",
    "grep -n 'brew upgrade openclaw-cli' docs/updating.md",
    "echo \"brew upgrade openclaw-cli\"",
    "git commit -m 'document brew upgrade openclaw-cli'",
    "npm i openclaw",
    "pnpm add -D @openclaw/plugin-sdk",
    "bash scripts/live.sh upgrade",
    "ls ~/.openclaw # brew upgrade openclaw-cli",
]


class GuardTests(unittest.TestCase):
    def test_blocked(self):
        for cmd in BLOCKED:
            with self.subTest(cmd=cmd):
                self.assertIsNotNone(guard.check_command(cmd, not_outdated))

    def test_allowed(self):
        for cmd in ALLOWED:
            with self.subTest(cmd=cmd):
                self.assertIsNone(guard.check_command(cmd, not_outdated))

    def test_bare_brew_upgrade(self):
        self.assertIsNone(guard.check_command("brew upgrade", not_outdated))
        self.assertIn("outdated", guard.check_command("brew upgrade", outdated))
        self.assertIn("could not confirm", guard.check_command("brew upgrade --greedy", broken))

    def run_hook(self, payload):
        return subprocess.run([sys.executable, "-I", HOOK], input=json.dumps(payload), capture_output=True, text=True)

    def test_hook_blocks_with_exit_2(self):
        r = self.run_hook({"tool_name": "Bash", "tool_input": {"command": "brew upgrade openclaw-cli"}})
        self.assertEqual(r.returncode, 2)
        self.assertIn("openclaw-safe-upgrade", r.stderr)

    def test_hook_allows_other_tools_and_commands(self):
        self.assertEqual(self.run_hook({"tool_name": "Read", "tool_input": {"file_path": "/x"}}).returncode, 0)
        self.assertEqual(self.run_hook({"tool_name": "Bash", "tool_input": {"command": "ls -la"}}).returncode, 0)

    def test_hook_fails_open_on_bad_input(self):
        r = subprocess.run([sys.executable, "-I", HOOK], input="not json", capture_output=True, text=True)
        self.assertEqual(r.returncode, 0)


if __name__ == "__main__":
    unittest.main()
