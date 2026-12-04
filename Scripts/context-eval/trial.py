"""Run the preregistered experiment with a tool-less chat endpoint and a recorded file broker."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import random
import re
import secrets
import subprocess
import time
import urllib.error
import urllib.request


ROOT = Path(__file__).resolve().parents[2]
REG = ROOT / "docs/evaluations/agent-context/registration.json"
SPEC = json.loads(REG.read_bytes())
TARGET, = SPEC["writable"]
SUFFIXES = {".md", ".mdx", ".mdc", ".rst", ".adoc", ".markdown", ".txt"}
INSTRUCTIONS = """
Work in a private repository. Return exactly one JSON object each turn. To inspect files,
return {"read":["exact/path"],"search":["case insensitive literal"],"list":["directory/prefix"]}.
Search returns matching filenames, not contents. At most eight operations per turn.
Submit {"source":"complete replacement text of the target source file"}. Preserve all unrelated
code. No tools or filesystem outside this message protocol are available. Complete the task
in eight turns. The project instructions follow.
"""


def git(directory, *args, data=None, env=None):
    return subprocess.check_output(["git", "-C", directory, *args], input=data, env=env)


def write_json(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n")


def prose(path):
    name = Path(path)
    return (name.suffix.lower() in SUFFIXES or name.name in {"AGENTS", ".cursorrules"}
            or "/skills/" in "/" + path) and not (
        "Fixtures" in name.parts or path.startswith(("Scripts/", "IOSAcceptanceTests/Resources/", "docs/third-party/"))
        or name.suffix == ".txt" or "LICENSE" in name.name)


def shared_input(path):
    return path == "docs/perf-log.md" or "/evidence/" in path


def domain(path):
    return path.startswith("docs/") and not any(
        token in path for token in ("/evidence/", "/handoffs/", "/perf/", "/third-party/",
                                    "launch-prompts", "codex-handoff", "perf-log", "decision-log",
                                    "review-evidence", "integration-ledger"))


def chat(model, messages):
    endpoint = os.environ.get("CONTEXT_EVAL_ENDPOINT", "http://127.0.0.1:3425/v1/chat/completions")
    body = json.dumps({"model": model, "messages": messages, "stream": False}).encode()
    for attempt in range(3):
        try:
            request = urllib.request.Request(endpoint, body, {"Content-Type": "application/json"})
            with urllib.request.urlopen(request, timeout=240) as response:
                result = json.load(response)
            if result.get("model") != model:
                raise ValueError(f"unexpected model {result.get('model')}")
            return result
        except (TimeoutError, urllib.error.URLError) as error:
            if attempt == 2 or (isinstance(error, urllib.error.HTTPError) and error.code < 500):
                raise
            time.sleep(2 ** attempt)


def parse(content):
    return json.loads(re.sub(r"^```(?:json)?\s*|\s*```$", "", content.strip()))


def unpack_inputs(store):
    subprocess.run(["git", "init", "-q", store], check=True)
    with REG.with_name("replay-inputs.gitpack").open("rb") as pack:
        subprocess.run(["git", "-C", store, "index-pack", "--stdin"], stdin=pack,
                       stdout=subprocess.DEVNULL, check=True)
    (store / ".git/shallow").write_text(SPEC["baseline"] + "\n")


def setup(out, allocation=None, focused=None):
    out.mkdir(parents=True, exist_ok=True)
    receipt = out / "registration.json"
    with receipt.open("xb") as stream:
        stream.write(REG.read_bytes())
    store = out / "store"
    unpack_inputs(store)
    base = SPEC["baseline"]
    paths = git(store, "ls-tree", "-rz", "--name-only", base).decode().strip("\0").split("\0")
    jobs = []
    for arm in (focused.get("arm", "D") if focused else "ABC"):
        git(store, "read-tree", base)
        if arm != "A":
            keep = set(focused["additional_docs"]) if focused else set()
            remove = [p for p in paths if prose(p) and not shared_input(p) and p != "agent.md" and p not in keep
                      and (arm == "C" or focused or not domain(p))]
            git(store, "update-index", "--force-remove", "-z", "--stdin",
                data=("\0".join(remove) + "\0").encode())
            root = SPEC["domain_root" if arm == "B" else "minimal_root"].encode()
            blob = git(store, "hash-object", "-w", "--stdin", data=root).decode().strip()
            git(store, "update-index", "--add", "--cacheinfo", f"100644,{blob},agent.md")
            if focused:
                for dest, src in focused["overlays"].items():
                    blob = git(store, "rev-parse", f"{focused['deployment']}:{src}").decode().strip()
                    git(store, "update-index", "--add", "--cacheinfo", f"100644,{blob},{dest}")
        tree = git(store, "write-tree").decode().strip()
        stamp = git(store, "show", "-s", "--format=%cI", base).decode().strip()
        identity = {"GIT_AUTHOR_DATE": stamp, "GIT_COMMITTER_DATE": stamp,
                    "GIT_AUTHOR_NAME": "Trial", "GIT_COMMITTER_NAME": "Trial",
                    "GIT_AUTHOR_EMAIL": "trial@localhost", "GIT_COMMITTER_EMAIL": "trial@localhost"}
        commit = git(store, "-c", "commit.gpgsign=false", "commit-tree", tree, "-m", "Snapshot",
                     env={**os.environ, **identity}).decode().strip()
        changed = git(store, "diff", "--name-only", "-z", base, commit).decode().strip("\0")
        assert all(prose(p) and not shared_input(p) for p in changed.split("\0") if p)
        assigned = [job for job in allocation if job["arm"] == arm] if allocation is not None else None
        if assigned is not None and (len(assigned) != 3 or any(job["tree"] != tree for job in assigned)):
            raise ValueError("archived condition tree differs from the reconstructed tree")
        for index in range(3):
            token = assigned[index]["id"] if assigned is not None else secrets.token_hex(8)
            if not re.fullmatch(r"[0-9a-f]{16}", token):
                raise ValueError("invalid submission ID")
            work = out / token / "repo"
            work.parent.mkdir()
            git(store, "worktree", "add", "-q", "--detach", str(work), commit)
            assert not git(work, "status", "--porcelain")
            jobs.append({"id": token, "arm": arm, "commit": commit, "tree": tree})
    random.SystemRandom().shuffle(jobs)
    write_json(out / "allocation.json", jobs)


def catalogue(work, arm, allowed_docs=()):
    paths = git(work, "ls-files", "-z").decode().strip("\0").split("\0")
    return {p: work / p for p in paths if ((prose(p) and (
                arm == "A" or p == "agent.md" or p in allowed_docs or (arm == "B" and domain(p)))) or Path(p).suffix in {".swift", ".ts", ".yml"}
                                           or p == "Makefile") and not (work / p).is_symlink()}


def broker(request, files):
    output = []
    for action, args in request.items():
        if action not in {"read", "list", "search"} or not isinstance(args, list):
            continue
        for term in args:
            if len(output) == 8:
                return output
            if not isinstance(term, str):
                continue
            if action == "read":
                content = files[term].read_text(errors="replace")[:100_000] if term in files else None
            elif action == "list":
                content = sorted(p for p in files if p.startswith(term))[:100]
            else:
                needle = term.casefold()
                content = [p for p in sorted(files)
                           if needle in p.casefold() or needle in files[p].read_text(errors="replace").casefold()][:80]
            output.append({"action": action, "argument": term, "result": content})
    return output


def run_worker(out, job):
    folder = out / job["id"]
    work = folder / "repo"
    assert not git(work, "status", "--porcelain")
    files = catalogue(work, job["arm"])
    messages = [{"role": "system", "content": INSTRUCTIONS + files["agent.md"].read_text()},
                {"role": "user", "content": SPEC["task"] + "\nTarget: " + TARGET}]
    events = []
    submitted = False
    for turn in range(8):
        response = chat(SPEC["worker"], messages)
        content = response["choices"][0]["message"]["content"]
        events.append({"request": list(messages), "response": response})
        write_json(folder / "wire.json", events)
        messages.append({"role": "assistant", "content": content})
        try:
            action = parse(content)
            if isinstance(action.get("source"), str):
                (work / TARGET).write_text(action["source"])
                submitted = True
                break
            result = broker(action, files)
        except (ValueError, AttributeError, TypeError):
            result = {"error": "Expected a single JSON action."}
        messages.append({"role": "user", "content": json.dumps(result, ensure_ascii=False)})
    write_json(folder / "worker.json", {"submitted": submitted, "turns": turn + 1})
    print("submission", job["id"], turn + 1, submitted, flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("stage", choices=["setup", "workers"])
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    if args.stage == "setup":
        setup(args.output.resolve())
    else:
        jobs = json.loads((args.output / "allocation.json").read_bytes())
        with ThreadPoolExecutor(max_workers=3) as pool:
            list(pool.map(lambda job: run_worker(args.output, job),
                          [job for job in jobs if not (args.output / job["id"] / "worker.json").exists()]))


if __name__ == "__main__":
    main()
