import hashlib
import os
from pathlib import Path
import subprocess


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
MAIN = "c8eda469a28c9f457c3e6eb58aaa18e139c6b727"
EDITOR = "0a4d2271ab604b136a9e7907aaab41e369f74fdc"
EXPORT = "c18305822275745100e1ec89667e8c47ea55b8da"
FORK = "109a5f0d16fb79661f11a60bd222cdedbbbf4d80"
PINS = {"main": MAIN, "editor": EDITOR, "export": EXPORT, "editor_base": FORK}
EDIT_DIR = "Packages/EditorKit/Sources/EditorKit/"
SHARED = EDIT_DIR + "MarkdownTextView+HighlightApply.swift"
CACHE = EDIT_DIR + "EditorNativeSourceCache.swift"
EDITOR_FILES = {
    EDIT_DIR + "EditorHighlightScheduler.swift",
    CACHE,
    EDIT_DIR + "MarkdownEditorView.swift",
    EDIT_DIR + "MarkdownTextViewCoordinator+SourceSync.swift",
    EDIT_DIR + "MarkdownTextViewCoordinator.swift",
    "Packages/MarkdownCore/Sources/MarkdownCore/HighlightScheduler.swift",
}
EXPORT_FILES = {
    "App/AppState+ExportHTML.swift",
    "App/AppState+ExportPDF.swift",
    "Packages/PreviewKit/Sources/PreviewKit/PreviewHTMLExportResult+Omissions.swift",
}
FIXTURE = "Fixtures/large-1mb.md"
FIXTURE_SHA = "d174f48ea6175db568abe44e5b71e82ee92f1cf9c0ed081d8f8308cc1961d247"
SUPPORT = "PerformanceTests/AppBackedEditorPerformanceTestSupport.swift"
PACED = "PerformanceTests/ReviewTyping.swift"
SCHEDULED = "PerformanceTests/AppBackedEditorPerformanceTests+ExportInput.swift"
PROBES = {
    SUPPORT: "3864d24f3cc6b37fc7ef8dad6b5d29710939e6c102bc5f364fad85a76c586dd1",
    PACED: "392f62a0ea05595ab078451145df71ae22fa7a995425fd8c754ea63c5621f14c",
    SCHEDULED: "f2aee26d1848329e5b62d9701c427ce0208cc54af59688e4d125d5051eda405a",
}
PAIR = "main combined combined main combined main main combined".split()
FOUR = ("main editor combined export editor export main combined "
        "export combined editor main combined main export editor").split()


def require(valid, reason):
    if not valid:
        raise ValueError(reason)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def git(*args):
    return subprocess.check_output(["git", "--no-replace-objects", *args], cwd=ROOT)


def production(base, head):
    require(git("merge-base", MAIN, head).decode().strip() == base, f"Wrong merge base for {head}")
    return set(git("diff", "--no-renames", "--name-only", base, head, "--", "App", "AppIOS",
                   "project.yml", "Package.resolved", ":(glob)Packages/*/Package.swift",
                   ":(glob)Packages/*/Sources/**").decode().splitlines())


def pinned_sources():
    require(production(FORK, EDITOR) == EDITOR_FILES | {SHARED}, "Unexpected #384 files")
    require(production(MAIN, EXPORT) == EXPORT_FILES, "Unexpected #390 files")
    require(git("show", f"{EDITOR}:{SHARED}") == git("show", f"{MAIN}:{SHARED}"), "Highlight differs")
    require(not git("diff", "--name-only", FORK, MAIN, "--", *sorted(EDITOR_FILES)),
            "Editor overlay would replace a main change")
    result = {}
    for name, revision, files in (("main", MAIN, (EDITOR_FILES | EXPORT_FILES) - {CACHE}),
                                  ("editor", EDITOR, EDITOR_FILES), ("export", EXPORT, EXPORT_FILES)):
        result[name] = {file: git("show", f"{revision}:{file}") for file in sorted(files)}
    return result


def prepare(source, lightweight=False):
    source.mkdir()
    subset = sorted((EDITOR_FILES | EXPORT_FILES | {SHARED, FIXTURE, "PerformanceTests"}) - {CACHE})
    command = ["git", "--no-replace-objects", "archive", MAIN, *(subset if lightweight else [])]
    with subprocess.Popen(command, stdout=subprocess.PIPE, cwd=ROOT) as archive:
        subprocess.run(["tar", "-xf", "-", "-C", source], stdin=archive.stdout, check=True)
        require(archive.wait() == 0, "Incomplete source archive")
    data = (source / FIXTURE).read_bytes()
    short = data[:data.index(b"## Section 00161")]
    require(sha(data) == FIXTURE_SHA and len(data) == 1048962 and len(short) == 132076
            and data.count(b"![") == 1274 and short.count(b"![") == 160, "Unexpected export fixture")
    (source / PACED).write_bytes(git("show", f"{EDITOR}:docs/evidence/2026-12-14-editor-ablation/ReviewTyping.swift"))
    (source / SCHEDULED).write_bytes(git("show", f"{EXPORT}:{SCHEDULED}"))
    subprocess.run(["git", "apply", "--whitespace=error", HERE / "probe.patch"], cwd=source, check=True,
                   env={**os.environ, "GIT_CEILING_DIRECTORIES": str(source.parent)})
    return test_hashes(source)


def test_hashes(source):
    hashes = {str(file.relative_to(source)): sha(file.read_bytes())
              for file in sorted((source / "PerformanceTests").rglob("*.swift"))}
    for path, expected in PROBES.items():
        require(hashes.get(path) == expected, f"Unexpected probe bytes in {path}")
    return hashes


def select_arm(source, arm, pinned, previous, tests):
    target = dict(pinned["main"])
    for change in ("editor", "export"):
        if arm in (change, "combined"):
            target.update(pinned[change])
    for path, content in target.items():
        file = source / path
        if previous.get(path) != content:
            file.write_bytes(content)
        require(file.read_bytes() == content, f"{arm} mismatch in {path}")
    require((source / CACHE).exists() == (CACHE in target), f"Wrong cache membership for {arm}")
    require(test_hashes(source) == tests, f"Test sources drifted in {arm}")
    return target


def arms(source, four, tests):
    pinned = pinned_sources()
    previous = pinned["main"]
    for arm in (("main", "export", "combined", "editor") if four else ("main", "combined")):
        previous = select_arm(source, arm, pinned, previous, tests)
        yield arm, {file: sha(content) for file, content in sorted(previous.items())}
