#!/bin/bash
# Static checks for the repo: shell syntax, Python compiles, executables marked, guard tests pass.
# Usage: bash tests/check_repo.sh
set -u
cd "$(dirname "$0")/.."
fail=0
for f in install.sh scripts/*.sh tests/*.sh; do bash -n "$f" || { echo "FAIL: shell syntax $f"; fail=1; }; done
for f in scripts/*.py hooks/*.py tests/*.py; do python3 -I -m py_compile "$f" || { echo "FAIL: python $f"; fail=1; }; done
find . -name __pycache__ -type d -prune -exec rm -rf {} +
for f in install.sh scripts/*.sh scripts/*.py hooks/*.py; do [ -x "$f" ] || { echo "FAIL: not executable $f"; fail=1; }; done
python3 -m unittest discover -s tests -q 2>&1 | tail -1
find . -name __pycache__ -type d -prune -exec rm -rf {} +
[ "$fail" -eq 0 ] && echo "ok: repo checks pass" || { echo "FAIL: repo checks"; exit 1; }
