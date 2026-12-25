#!/usr/bin/env bash
set -euo pipefail

# Shift-Left guard: fail if any tracked file contains literal secret-scanner signatures
# (tests must assemble synthetic fixtures dynamically via string interpolation/joining).
python3 - <<'PY'
import pathlib, re, subprocess, sys

patterns = [
    ("Google API Key", re.compile(r"AIza[0-9A-Za-z_-]{20,}")),
    ("OpenAI Key", re.compile(r"(?<![A-Za-z0-9_-])sk-(?:proj-|svcacct-|live-|test-)?[A-Za-z0-9_-]{20,}")),
    ("GitHub Token", re.compile(r"(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{22,})")),
    ("AWS Access Key", re.compile(r"(?<![A-Za-z0-9_])(?:AKIA|ASIA)[0-9A-Z]{16}(?![A-Za-z0-9_])")),
    ("Slack Token", re.compile(r"xox[baprs]-[0-9A-Za-z-]{10,}")),
]

files = subprocess.check_output(["git", "ls-files"], text=True).splitlines()
hits = []
for rel in files:
    p = pathlib.Path(rel)
    if not p.is_file():
        continue
    try:
        text = p.read_text(encoding="utf-8")
    except Exception:
        continue
    for lineno, line in enumerate(text.splitlines(), 1):
        for name, rx in patterns:
            if rx.search(line):
                hits.append(f"{rel}:{lineno}: [{name}] {line.strip()[:100]}")

if hits:
    print("ERROR: Literal secret-like patterns found in tracked files (use runtime string assembly in tests):", file=sys.stderr)
    for h in hits:
        print("  " + h, file=sys.stderr)
    sys.exit(1)

print("OK: 0 literal secret patterns across all tracked files.")
PY
