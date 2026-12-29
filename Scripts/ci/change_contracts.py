"""Check repository-wide change policies against the two trees under review."""

import argparse
import json
from pathlib import PurePosixPath
import re
import subprocess


SWIFT = "Packages/PreviewKit/Sources/PreviewKit/BridgeMessage.swift"
SWIFT_SCHEMAS = {SWIFT, "Packages/PreviewKit/Sources/PreviewKit/ExportBridgeMessages.swift"}
TYPESCRIPT = "preview-src/src/bridge.ts"
PREVIEW_BUNDLE = "App/Resources/preview/bundle.js"
VERSION_LINES = {
    SWIFT: re.compile(r"^\s*public static let protocolVersion\s*=\s*(\d+)\s*$", re.M),
    TYPESCRIPT: re.compile(r"^export const PROTOCOL_VERSION\s*=\s*(\d+);\s*$", re.M),
}
TS_TRANSPORT_BODY = re.compile(
    r"^(export function postBridgeMessage\([^\n()]*\): void) \{\n(?:[ \t][^{}\n]*\n|\n)*\}$", re.M)


def version(text, language):
    values = VERSION_LINES[language].findall(text)
    if len(values) != 1:
        raise ValueError(f"{language}: expected exactly one bridge version")
    return int(values[0])


def bridge_violations(old, new, changed):
    native = SWIFT_SCHEMAS.intersection(changed)
    if not native and TYPESCRIPT not in changed:
        return []
    swift_version = version(new(SWIFT), SWIFT)
    ts_after = TS_TRANSPORT_BODY.sub(r"\1 {}", new(TYPESCRIPT))
    if swift_version != version(ts_after, TYPESCRIPT):
        return ["the Swift and TypeScript bridge versions differ"]
    ts_before = TS_TRANSPORT_BODY.sub(r"\1 {}", old(TYPESCRIPT))
    if not native and ts_before == ts_after:
        return []
    swift_line = VERSION_LINES[SWIFT]
    swift_shape = bool(native - {SWIFT}) or swift_line.sub("", old(SWIFT)) != swift_line.sub("", new(SWIFT))
    ts_line = VERSION_LINES[TYPESCRIPT]
    ts_shape = ts_line.sub("", ts_before) != ts_line.sub("", ts_after)
    if not native or TYPESCRIPT not in changed or swift_version <= version(old(SWIFT), SWIFT) or swift_shape != ts_shape:
        return ["mirror the bridge change in Swift and TypeScript and increment the protocol version"]
    return []


def dependencies(path, text):
    if path == "project.yml":
        names = set()
        in_packages = False
        for line in text.splitlines():
            if re.fullmatch(r"packages:\s*", line):
                in_packages = True
                continue
            if in_packages and line and not line[0].isspace():
                break
            if in_packages:
                match = re.fullmatch(r"[ \t]{2}([A-Za-z0-9_.-]+):\s*(?:#.*)?", line)
                if match:
                    names.add(match[1].lower())
        return names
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
            if not re.fullmatch(r"docs/(?:decisions|perf)/\d{4}-\d{2}-\d{2}-[A-Za-z0-9]+(?:[.-][A-Za-z0-9]+)*\.md", path):
                errors.append(f"{path}: use a dated file name for this record")
    for path, entries in [("docs/decision-log.md", r"^\|\s*\d{4}-\d{2}-\d{2}\s*\|"),
                          ("docs/perf-log.md", r"^## ")]:
        if path in changed and len(re.findall(entries, new(path), re.M)) > len(re.findall(entries, old(path), re.M)):
            errors.append(f"{path}: add the new record in a dated file")
    introduced = set()
    for path in changed:
        if PurePosixPath(path).name in {"Package.resolved", "Package.swift", "package.json", "project.yml"}:
            introduced.update(dependencies(path, new(path)) - dependencies(path, old(path)))
    if introduced and not any(re.fullmatch(r"docs/decisions/[^/]+\.md", path) for path in added):
        errors.append(f"add a decision record for the new dependencies: {', '.join(sorted(introduced))}")
    errors.extend(bridge_violations(old, new, changed))
    if (SWIFT_SCHEMAS.intersection(changed) or TYPESCRIPT in changed) and (
            PREVIEW_BUNDLE not in changed or not new(PREVIEW_BUNDLE)):
        errors.append(f"bridge change: regenerate {PREVIEW_BUNDLE} with make preview-bundle")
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
