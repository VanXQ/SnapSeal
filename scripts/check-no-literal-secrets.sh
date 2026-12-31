#!/usr/bin/env bash
set -euo pipefail

# Shift-Left guard:
# 1. Fail if any tracked or untracked (non-ignored) text file contains literal secret-scanner
#    signatures (tests must assemble synthetic fixtures dynamically via string interpolation/joining).
# 2. Fail if any text file contains a personal home directory path or local OS username.
# 3. Never echo matched line contents to stdout/stderr (prints only `path:line: [Category]`).
# 4. Use NUL-delimited filenames and fail explicitly on any file read/decode error.
TARGET_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$TARGET_DIR"

python3 - <<'PY'
import getpass
import os
import pathlib
import re
import subprocess
import sys

secret_patterns = [
    ("Google API Key", re.compile(r"AIza[0-9A-Za-z_-]{20,}")),
    ("OpenAI Key", re.compile(r"(?<![A-Za-z0-9_-])sk-(?:proj-|svcacct-|live-|test-)?[A-Za-z0-9_-]{20,}")),
    ("GitHub Token", re.compile(r"(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{22,})")),
    ("AWS Access Key", re.compile(r"(?<![A-Za-z0-9_])(?:AKIA|ASIA)[0-9A-Z]{16}(?![A-Za-z0-9_])")),
    ("Slack Token", re.compile(r"xox[baprs]-[0-9A-Za-z-]{10,}")),
]

# Generic /Users/<name> and /home/<name> guard with explicit synthetic/system allowlist.
# Trailing sentence periods (e.g. "/Users/alice.") are excluded from the captured username.
home_path_rx = re.compile(r"(?<![A-Za-z0-9._-])/(?:Users|home)/([A-Za-z0-9_-](?:[A-Za-z0-9._-]*[A-Za-z0-9_-])?)")
allowed_home_users = {
    "shared",
    "guest",
    "deleted",
    "alice",
    "alice.smith",
    "bob",
    "charlie",
    "dev_user",
    "example",
    "user",
    "username",
    "yourname",
}

# Runtime local-user & local-home detection (never embeds real usernames in the public repo).
generic_skip_usernames = allowed_home_users | {
    "root",
    "admin",
    "runner",
    "ubuntu",
    "macos",
    "test",
    "build",
    "staff",
    "local",
    "ci",
    "github",
}

local_home_patterns = []
local_user_patterns = []

home_path_str = os.path.expanduser("~")
if home_path_str and home_path_str != "~" and home_path_str.count("/") >= 2:
    home_leaf = pathlib.Path(home_path_str).name.lower()
    if home_leaf and home_leaf not in allowed_home_users:
        local_home_patterns.append(re.compile(re.escape(home_path_str), re.IGNORECASE))

candidate_local_users = set()
try:
    candidate_local_users.add(getpass.getuser())
except Exception:
    pass
for env_key in ("USER", "LOGNAME"):
    val = os.environ.get(env_key)
    if val:
        candidate_local_users.add(val)
if home_path_str and home_path_str != "~":
    candidate_local_users.add(pathlib.Path(home_path_str).name)

for uname in sorted(candidate_local_users):
    cleaned = uname.strip()
    if len(cleaned) >= 4 and cleaned.lower() not in generic_skip_usernames:
        local_user_patterns.append(
            re.compile(r"(?<![A-Za-z0-9_])" + re.escape(cleaned) + r"(?![A-Za-z0-9_])", re.IGNORECASE)
        )


def git_ls_nul(args):
    raw = subprocess.check_output(["git", "ls-files", "-z"] + args)
    return [os.fsdecode(entry) for entry in raw.split(b"\x00") if entry]


try:
    deleted_paths = set(git_ls_nul(["--deleted"]))
    candidate_paths = git_ls_nul(["--cached", "--others", "--exclude-standard"])
except subprocess.CalledProcessError as exc:
    print(f"ERROR: git ls-files failed (exit {exc.returncode}).", file=sys.stderr)
    sys.exit(1)

seen = set()
files = []
for rel in candidate_paths:
    if rel in deleted_paths or rel in seen:
        continue
    seen.add(rel)
    files.append(rel)

hits = []
read_errors = []

allowed_binary_extensions = {
    ".png",
    ".jpg",
    ".jpeg",
    ".gif",
    ".webp",
    ".icns",
    ".ico",
    ".pdf",
    ".ttf",
    ".otf",
    ".woff",
    ".woff2",
    ".car",
}

for rel in files:
    if os.path.islink(rel) or os.path.isdir(rel):
        continue
    if not os.path.exists(rel):
        read_errors.append(f"{rel}: path listed by git does not exist")
        continue

    try:
        with open(rel, "rb") as fh:
            raw = fh.read()
    except OSError as exc:
        reason = exc.strerror or str(exc)
        read_errors.append(f"{rel}: failed to read ({reason})")
        continue

    # Only allow NUL-containing files for explicitly recognized binary asset extensions.
    # Never silently skip text/source or unknown files that contain embedded NUL bytes.
    if b"\x00" in raw:
        suffix = pathlib.Path(rel).suffix.lower()
        if suffix in allowed_binary_extensions:
            continue
        read_errors.append(f"{rel}: unexpected NUL byte in text/source file (refusing to skip scan)")
        continue

    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as exc:
        read_errors.append(f"{rel}: failed to decode as UTF-8 ({exc.reason})")
        continue

    for lineno, line in enumerate(text.splitlines(), 1):
        line_categories = []

        for name, rx in secret_patterns:
            if rx.search(line):
                line_categories.append(name)

        matched_home_dir = False
        for m in home_path_rx.finditer(line):
            captured = m.group(1).lower()
            if captured not in allowed_home_users:
                matched_home_dir = True
                break
        if not matched_home_dir:
            for rx in local_home_patterns:
                if rx.search(line):
                    matched_home_dir = True
                    break
        if matched_home_dir:
            line_categories.append("Personal Home Directory")

        for rx in local_user_patterns:
            if rx.search(line):
                line_categories.append("Personal Username")
                break

        for category in dict.fromkeys(line_categories):
            hits.append(f"{rel}:{lineno}: [{category}]")

failed = False
if read_errors:
    failed = True
    print("ERROR: Failed to read/decode files during secret & privacy scan:", file=sys.stderr)
    for err in read_errors:
        print("  " + err, file=sys.stderr)

if hits:
    failed = True
    print("ERROR: Disallowed literal secrets or personal paths/usernames found:", file=sys.stderr)
    for hit in hits:
        print("  " + hit, file=sys.stderr)

if failed:
    sys.exit(1)

print(f"OK: 0 secret or personal-path violations across {len(files)} file(s).")
PY
