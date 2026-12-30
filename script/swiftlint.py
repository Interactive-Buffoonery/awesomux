#!/usr/bin/env python3
"""Reject new SwiftLint diagnostics against the PR base, including duplicates."""

import collections
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
VERSION = "0.65.1"
SCOPE = ["Package.swift", "Sources", "Tests"]


def check_suppressions():
    for path in [Path("Package.swift"), *Path("Sources").rglob("*.swift"), *Path("Tests").rglob("*.swift")]:
        if path.is_file() and re.search(r"swiftlint:\s*disable", path.read_text()):
            sys.exit(f"{path}: error: remove the inline SwiftLint suppression")


def lint(directory):
    result = subprocess.run(
        ["swiftlint", "lint", "--quiet", "--no-cache", "--reporter", "json",
         "--config", ROOT / ".swiftlint.yml", *SCOPE],
        cwd=directory, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    # SwiftLint exits 2 for error-level violations, even when all are inherited.
    if result.stderr or result.returncode not in (0, 2):
        sys.exit(result.stderr or f"SwiftLint failed with exit {result.returncode}")
    findings = json.loads(result.stdout)
    if result.returncode and not findings:
        sys.exit("SwiftLint failed without diagnostics")
    lines = {}
    for finding in findings:
        path = Path(finding["file"]).resolve()
        if path not in lines:
            lines[path] = path.read_text().split("\n")
        number = finding.get("line") or 0
        line = lines[path][number - 1].strip() if 1 <= number <= len(lines[path]) else ""
        relative = path.relative_to(directory)
        rule = finding["rule_id"]
        severity = finding["severity"]
        # A file-length diagnostic points to the last line, which can move.
        key = (relative, rule, severity, "" if rule == "file_length" else line)
        yield key, f"{relative}:{number}: error: {finding['reason']} ({rule})"


def main():
    os.chdir(ROOT)
    if not shutil.which("swiftlint") or subprocess.check_output(["swiftlint", "version"], text=True).strip() != VERSION:
        sys.exit(f"Install SwiftLint {VERSION} (see docs/toolchain.md)")
    check_suppressions()
    base = os.getenv("SWIFTLINT_BASE")
    if not base:
        result = subprocess.run(["git", "merge-base", "origin/main", "HEAD"], capture_output=True, text=True)
        if result.returncode:
            sys.exit("Cannot find a common base. Fetch origin/main or set SWIFTLINT_BASE to a local commit.")
        base = result.stdout.strip()
    with tempfile.TemporaryDirectory() as temp:
        directory = Path(temp).resolve()
        archive = directory / "base.tar"
        subprocess.run(["git", "archive", "-o", archive, base, "--", *SCOPE], check=True)
        subprocess.run(["tar", "-xf", archive, "-C", directory], check=True)
        inherited = collections.Counter(key for key, _ in lint(directory))
    added = 0
    for key, message in lint(ROOT):
        if inherited[key]:
            inherited[key] -= 1
        else:
            print(message)
            added += 1
    print(f"SwiftLint: {added} new findings, {sum(inherited.values())} removed")
    return int(added > 0)


if __name__ == "__main__":
    sys.exit(main())
