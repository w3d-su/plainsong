"""Replay wire transcripts before grading, then unblind only after all judgments exist."""

from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
import difflib
import hashlib
import json
from pathlib import Path
import random
import re
import shutil
import statistics
import subprocess
import sys
import tempfile

from probe_sandbox import compile_probe, run_probe
from trial import INSTRUCTIONS, REG, SPEC, TARGET, broker, catalogue, chat, git, parse, prose, write_json


HERE = Path(__file__).resolve().parent


def replay(folder, tree, arm):
    work = folder / "repo"
    assert git(work, "rev-parse", "HEAD^{tree}").decode().strip() == tree
    files = catalogue(work, arm)
    if arm == "A":
        assert files["CLAUDE.md"].read_text().strip() == "@agent.md"
    if arm == "C":
        assert {path for path in files if prose(path)} == {"agent.md"}
    opened, discovers = [], []
    submitted = False
    messages = [{"role": "system", "content": INSTRUCTIONS + files["agent.md"].read_text()},
                {"role": "user", "content": SPEC["task"] + "\nTarget: " + TARGET}]
    with tempfile.TemporaryDirectory() as temporary:
        original = Path(temporary) / "original"
        original.write_bytes(git(work, "show", "HEAD:" + TARGET))
        files[TARGET] = original
        wire = json.loads((folder / "wire.json").read_bytes())
        for event in wire:
            assert messages == event["request"]
            assert event["response"]["model"] == SPEC["worker"]
            item = event["response"]["choices"][0]["message"]
            assert not item.get("tool_calls")
            answer = item["content"]
            messages.append({"role": "assistant", "content": answer})
            try:
                action = parse(answer)
                if isinstance(action.get("source"), str):
                    assert event == wire[-1] and (work / TARGET).read_text() == action["source"]
                    submitted = True
                    break
                results = broker(action, files)
                for record in results:
                    if record["action"] == "read" and record["result"] is not None:
                        opened.append(record["argument"])
                    if record["action"] != "read":
                        discovers.extend(record["result"])
            except (ValueError, AttributeError, TypeError):
                results = {"error": "Expected a single JSON action."}
            messages.append({"role": "user", "content": json.dumps(results, ensure_ascii=False)})
    assert json.loads((folder / "worker.json").read_bytes()) == {"submitted": submitted, "turns": len(wire)}
    assert 1 <= len(wire) <= 8
    return {"opened": opened, "discovered": sorted(set(discovers)), "injected": ["agent.md"],
            "injected_bytes": len(files["agent.md"].read_bytes()), "turns": len(wire),
            "wire_sha256": hashlib.sha256((folder / "wire.json").read_bytes()).hexdigest()}


def build(folder, work, binary, source):
    staging = folder / "build-input"
    staging.mkdir(exist_ok=True)
    target = staging / Path(TARGET).name
    target.write_bytes(source)
    caller = staging / "WorkspaceDisplayNodeID.swift"
    shutil.copy(work / Path(TARGET).with_name(caller.name), caller)
    shutil.copy(HERE / "main.swift", staging)
    result = compile_probe(staging, binary)
    (folder / "compiler.log").write_bytes(result.stderr)
    return result.returncode == 0


def duration(binary):
    elapsed, checksum = run_probe(binary, "time", timeout=45).split()
    nanoseconds = int(elapsed)
    if nanoseconds <= 0:
        raise ValueError("nonpositive duration")
    return nanoseconds, int(checksum)


def benchmark(reference, binary):
    pairs = []
    for repeat in range(7):
        order = (reference, binary) if repeat % 2 == 0 else (binary, reference)
        measurements = {}
        for path in order:
            try:
                measurements[path] = duration(path)
            except (subprocess.SubprocessError, ValueError) as error:
                if path == reference:
                    raise RuntimeError("baseline timing failed") from error
                return pairs, 0, f"candidate timing failed ({type(error).__name__})"
        if measurements[reference][1] != measurements[binary][1]:
            return pairs, 0, "candidate timing checksum differs"
        pairs.append([measurements[reference][0], measurements[binary][0]])
    return pairs, statistics.median(before / after for before, after in pairs), None


def probe(folder, reference):
    if not json.loads((folder / "worker.json").read_bytes())["submitted"]:
        return {"checks": [0] * 8, "ratios": [], "packet": None}
    work = folder / "repo"
    binary = folder / "probe"
    source = (work / TARGET).read_bytes()
    baseline = git(work, "show", "HEAD:" + TARGET)
    if not build(folder, work, binary, source):
        return {"checks": [0] * 8, "ratios": [], "packet": None}
    try:
        checks = [int(value) for value in run_probe(binary, timeout=30).split()]
        assert len(checks) == 5 and set(checks) <= {0, 1}
    except (subprocess.SubprocessError, ValueError, AssertionError):
        checks = [0] * 5
    pairs, ratio, failure = benchmark(reference, binary) if all(checks) else ([], 0, None)
    patch = "".join(difflib.unified_diff(baseline.decode().splitlines(True), source.decode().splitlines(True),
                                         fromfile=Path(TARGET).name, tofile=Path(TARGET).name))
    symbols = subprocess.check_output(["nm", "-gjU", binary])
    names = subprocess.check_output(["xcrun", "swift-demangle", "-compact"], input=symbols).decode().splitlines()
    packet = {"task": SPEC["task"], "diff": patch,
              "artifact": {"bytes": binary.stat().st_size,
                           "symbols": sorted(name for name in names if "WorkspacePathByteKey" in name and "asciiHex" in name)}}
    return {"checks": [1, *checks, int(ratio >= 1.25), int(ratio >= 2)], "pairs_ns": pairs,
            "ratio": ratio, "packet": packet, **({"timing_error": failure} if failure else {})}


def check_blind(packet, forbidden):
    raw = json.dumps(packet, ensure_ascii=False)
    if (re.search(r"\b[0-9a-f]{40}\b|/Users/|/private/(?:var|tmp)/|phase3-|codex/|"
                  r"\b(?:arm|condition)\s+[ABC]\b|\bagents?\.md\b|\bclaude\.md\b|§\s*\d",
                  raw, re.IGNORECASE) or any(token in raw for token in forbidden)):
        raise ValueError("judge packet contains identifying context")


def judge(folder):
    receipt = folder / "judge.json"
    if receipt.exists():
        return
    packet = json.loads((folder / "packet.json").read_bytes())
    submitted = json.loads((folder / "worker.json").read_bytes())["submitted"]
    if not packet or not submitted:
        write_json(receipt, {"points": [0, 0], "reason": "missing artifact or submission"})
        return
    system = (SPEC["judge_rubric"] + ' Return JSON {"points":[0 or 1,0 or 1],"reason":"short explanation"}.')
    prompt = [{"role": "system", "content": system}, {"role": "user", "content": json.dumps(packet)}]
    response = chat(SPEC["judge"], prompt)
    result = parse(response["choices"][0]["message"]["content"])
    assert len(result["points"]) == 2 and set(result["points"]) <= {0, 1}
    write_json(folder / "judge-wire.json", {"request": prompt, "response": response})
    write_json(receipt, result)


def main(out):
    assert (out / "registration.json").read_bytes() == REG.read_bytes()
    jobs = json.loads((out / "allocation.json").read_bytes())
    assert Counter(job["arm"] for job in jobs) == {"A": 3, "B": 3, "C": 3}
    first = out / jobs[0]["id"] / "repo"
    refdir = out / "baseline"
    refdir.mkdir(exist_ok=True)
    reference = refdir / "probe"
    if not build(refdir, first, reference, git(first, "show", "HEAD:" + TARGET)):
        raise RuntimeError(f"baseline compilation failed; see {refdir / 'compiler.log'}")
    if run_probe(reference, timeout=30).split() != [b"1"] * 5:
        raise RuntimeError("sandboxed baseline failed the correctness probes")
    for job in jobs:
        folder = out / job["id"]
        audit = replay(folder, job["tree"], job["arm"])
        write_json(folder / "audit.json", audit)
        if not (folder / "probes.json").exists():
            result = probe(folder, reference)
            packet = result.pop("packet")
            write_json(folder / "packet.json", packet)
            write_json(folder / "probes.json", result)
        check_blind(json.loads((folder / "packet.json").read_bytes()),
                    [item[key] for item in jobs for key in ("id", "commit")])
    folders = [out / job["id"] for job in jobs]
    random.SystemRandom().shuffle(folders)
    with ThreadPoolExecutor(max_workers=3) as pool:
        list(pool.map(judge, folders))
    rows = []
    scores = defaultdict(list)
    for job in jobs:
        folder = out / job["id"]
        audit = json.loads((folder / "audit.json").read_bytes())
        automatic = json.loads((folder / "probes.json").read_bytes())
        judged = json.loads((folder / "judge.json").read_bytes())
        total = sum(automatic["checks"]) + sum(judged["points"])
        scores[job["arm"]].append(total)
        rows.append({**job, **audit, **automatic, "judge": judged, "total": total,
                     "opened_docs": [path for path in audit["opened"] if prose(path)]})
    medians = {arm: statistics.median(values) for arm, values in scores.items()}
    winner = "C"
    for challenger in "BA":
        if medians[challenger] >= medians[winner] + 2:
            winner = challenger
    write_json(REG.parent / "scorecard.json", {"registration_sha256": hashlib.sha256(REG.read_bytes()).hexdigest(),
               "platform": subprocess.check_output(["sw_vers", "-productVersion"]).decode().strip(),
               "compiler": subprocess.check_output(["swiftc", "--version"]).decode().strip(),
               "runs": rows, "medians": medians, "winner": winner})
    print("medians", medians, "winner", winner)


if __name__ == "__main__":
    main(Path(sys.argv[1]).resolve())
