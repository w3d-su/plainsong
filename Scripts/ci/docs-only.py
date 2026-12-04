import subprocess
import sys


def is_document(path):
    if b"/" not in path:
        return path in (b"CLAUDE.md", b"CHANGELOG.md") or (path.startswith(b"README") and path.endswith(b".md"))
    if path == b"docs/perf-log.md" or path.startswith((b"docs/evidence/", b"docs/evaluations/", b"docs/ios/evidence/", b"docs/third-party/")):
        return False
    return path.startswith(b"docs/") and path.endswith((b".md", b".txt", b".png", b".jpg", b".jpeg", b".webp", b".gif", b".pdf"))


def docs_only(base, head):
    diff = subprocess.run(
        ["git", "diff", "--name-only", "--no-renames", "-z", base, head, "--"],
        stdout=subprocess.PIPE,
    )
    paths = diff.stdout.split(b"\0")[:-1]
    return diff.returncode == 0 and bool(paths) and all(map(is_document, paths))


if __name__ == "__main__":
    print(str(docs_only(*sys.argv[1:])).lower())
