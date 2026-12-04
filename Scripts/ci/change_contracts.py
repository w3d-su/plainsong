"""Check repository-wide change policies against the two trees under review."""

import argparse
import json
from pathlib import PurePosixPath
import re
import subprocess


SWIFT = "Packages/PreviewKit/Sources/PreviewKit/BridgeMessage.swift"
SWIFT_SCHEMAS = {SWIFT, "Packages/PreviewKit/Sources/PreviewKit/ExportBridgeMessages.swift"}
TYPESCRIPT = "preview-src/src/bridge.ts"


def version(text, language):
    pattern = (r"^\s*public static let protocolVersion\s*=\s*(\d+)\s*$" if language == SWIFT else
               r"^export const PROTOCOL_VERSION\s*=\s*(\d+);\s*$")
    values = re.findall(pattern, text, re.MULTILINE)
    if len(values) != 1:
        raise ValueError(f"{language}: expected exactly one bridge version")
    return int(values[0])


def dependencies(path, text):
    if path.endswith("/Package.swift") or path == "Package.swift":
        return {identity.lower() for identity in re.findall(
            r'(?m)^[ \t]*\.package\s*\(\s*(?:name\s*:\s*"[^"]+"\s*,\s*)?(?:url|id)\s*:\s*"([^"]+)"', text)}
    data = json.loads(text) if text else {}
    if path.endswith("Package.resolved"):
        return {pin["identity"].lower() for pin in data.get("pins", [])}
    return {name for key in ("dependencies", "devDependencies", "optionalDependencies", "peerDependencies")
            for name in data.get(key, {})}


def violations(old, new, added, changed):
    errors = []
    for path in added:
        if any(part.endswith(".xcodeproj") for part in PurePosixPath(path).parts):
            errors.append(f"{path}: the Xcode project is generated from project.yml")
        if path.startswith(("docs/decisions/", "docs/perf/")) and path.endswith(".md"):
            if not re.fullmatch(r"docs/(?:decisions|perf)/\d{4}-\d{2}-\d{2}-[a-z0-9]+(?:-[a-z0-9]+)*\.md", path):
                errors.append(f"{path}: use a dated file name for this record")
    for path, entries in [("docs/decision-log.md", r"^\|\s*\d{4}-\d{2}-\d{2}\s*\|"),
                          ("docs/perf-log.md", r"^## ")]:
        if path in changed and len(re.findall(entries, new(path), re.M)) > len(re.findall(entries, old(path), re.M)):
            errors.append(f"{path}: add the new record in a dated file")
    introduced = set()
    for path in changed:
        if PurePosixPath(path).name in {"Package.resolved", "Package.swift", "package.json"}:
            introduced.update(dependencies(path, new(path)) - dependencies(path, old(path)))
    if introduced and not any(re.fullmatch(r"docs/decisions/[^/]+\.md", path) for path in added):
        errors.append(f"add a decision record for the new dependencies: {', '.join(sorted(introduced))}")
    if (SWIFT_SCHEMAS | {TYPESCRIPT}).intersection(changed):
        current = version(new(SWIFT), SWIFT)
        if current != version(new(TYPESCRIPT), TYPESCRIPT):
            errors.append("the Swift and TypeScript bridge versions differ")
        if SWIFT_SCHEMAS.intersection(changed) and (TYPESCRIPT not in changed or current <= version(old(SWIFT), SWIFT)):
            errors.append("mirror the Swift bridge change in TypeScript and increment the protocol version")
    return errors


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base")
    parser.add_argument("head")
    args = parser.parse_args()

    def names(*extra):
        result = subprocess.check_output(["git", "diff", "--no-renames", "--name-only", "-z",
                                          *extra, args.base, args.head, "--"])
        return set(result.decode().rstrip("\0").split("\0")) - {""}

    added, removed, changed = names("--diff-filter=A"), names("--diff-filter=D"), names()

    def contents(revision, missing):
        def read(path):
            if path in missing:
                return ""
            return subprocess.check_output(["git", "show", f"{revision}:{path}"]).decode()
        return read

    errors = violations(contents(args.base, added), contents(args.head, removed), added, changed)
    for message in errors:
        print(message)
    raise SystemExit(bool(errors))


if __name__ == "__main__":
    main()
