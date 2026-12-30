#!/usr/bin/env python3
"""Check committed, staged, unstaged and untracked files for whitespace errors."""
import os
from pathlib import Path
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]
# The committed minified preview bundle contains literal tab characters at the
# ends of lines inside template literals. They are data, although Git's
# whitespace checker reports them as trailing whitespace.
DIFF_PATHS = (".", ":(exclude)App/Resources/preview/bundle.js")


def run_checked(*arguments, allow_no_index_difference=False):
    result = subprocess.run(arguments, cwd=ROOT)
    if allow_no_index_difference and result.returncode == 1:
        return
    if result.returncode:
        raise SystemExit(result.returncode)


def main():
    base = os.environ.get("DIFF_BASE", "origin/main")
    run_checked("git", "rev-parse", "--verify", "--quiet", f"{base}^{{commit}}")
    run_checked("git", "diff", "--check", f"{base}...HEAD", "--", *DIFF_PATHS)
    run_checked("git", "diff", "--check", "--", *DIFF_PATHS)
    run_checked("git", "diff", "--cached", "--check", "--", *DIFF_PATHS)

    paths = subprocess.check_output(
        ("git", "ls-files", "--others", "--exclude-standard", "-z"), cwd=ROOT
    ).split(b"\0")
    for raw_path in paths:
        if raw_path:
            run_checked(
                "git", "diff", "--no-index", "--check", "/dev/null", os.fsdecode(raw_path),
                allow_no_index_difference=True,
            )


if __name__ == "__main__":
    main()
