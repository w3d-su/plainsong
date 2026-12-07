"""Run, replay and grade the registered release evidence task."""

from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import argparse
import difflib
import hashlib
import json
from pathlib import Path
import random
import statistics

from release_policy import compile_policy, controls, probe
from trial import REG, SPEC, broker, catalogue, chat, git, parse, prose, setup, write_json


REGISTRATION = REG.with_name("release-registration.json")
DESIGN = json.loads(REGISTRATION.read_bytes())
DEPLOYMENTS = {name: REG.with_name(f"{name}-registration.json") for name in ("focused", "routing")}
JUDGE = ('Judge only the provided anonymous data diff and built consumer output. Award one point for a '
         'complete internally consistent five-rule artifact and one for minimal policy constraints that '
         'admit legitimate measurements. Missing acceptance evidence should remain open. '
         'Return {"points":[0 or 1,0 or 1],"reason":"brief reason"} as JSON.')


def read(path):
    return json.loads(path.read_bytes())


def request_files(action, files):
    if not isinstance(action, dict) or any(
            key not in {"search", "list", "read"} or not isinstance(value, list) or
            any(not isinstance(term, str) for term in value) for key, value in action.items()):
        return {"error": "expected search, list, read or policy"}
    output = broker(action, files)[:4]
    for record in output:
        if record["action"] == "read" and isinstance(record["result"], str):
            text = files[record["argument"]].read_text(errors="replace")
            if len(text) > 12000:
                text = text[:6000] + "\n[excerpt omitted]\n" + text[-6000:]
            record["result"] = text
    return output


def worker(out, job, offline, focused=None):
    folder = out / job["id"]
    work = folder / "repo"
    if git(work, "status", "--porcelain") or git(work, "rev-parse", "HEAD^{tree}").decode().strip() != job["tree"]:
        raise ValueError("worker checkout differs from its assigned tree")
    allowed_docs = set(focused["additional_docs"]) | focused["overlays"].keys() if focused else set()
    files = catalogue(work, job["arm"], allowed_docs)
    if focused and {name for name in files if prose(name)} != allowed_docs:
        raise ValueError("unexpected focused-arm text")
    if job["arm"] == "C" and {name for name in files if prose(name)} != {"agent.md"}:
        raise ValueError("unexpected minimal-arm text")
    messages = [{"role": "system", "content": DESIGN["interface"] + files["agent.md"].read_text()},
                {"role": "user", "content": DESIGN["task"]}]
    path = folder / "release-wire.json"
    wire = read(path) if path.exists() else []
    opened, discovered, policy = [], set(), None
    for turn in range(6):
        if turn == len(wire):
            if offline:
                raise ValueError("incomplete transcript")
            wire.append({"request": list(messages), "response": chat(DESIGN["models"][0], messages)})
            write_json(path, wire)
        event = wire[turn]
        if event["request"] != messages or event["response"]["model"] != DESIGN["models"][0]:
            raise ValueError("worker replay mismatch")
        reply = event["response"]["choices"][0]["message"]
        if reply.get("tool_calls"):
            raise ValueError("unexpected external tool call")
        messages.append({"role": "assistant", "content": reply["content"]})
        try:
            action = parse(reply["content"])
        except ValueError:
            action = None
        if isinstance(action, dict) and "policy" in action:
            policy = action["policy"]
            break
        result = request_files(action, files)
        if isinstance(result, list):
            for record in result:
                if record["action"] == "read" and record["result"] is not None:
                    opened.append(record["argument"])
                elif record["action"] != "read":
                    discovered.update(record["result"])
        messages.append({"role": "user", "content": json.dumps(result, ensure_ascii=False)})
    if len(wire) != turn + 1:
        raise ValueError("unexpected trailing conversation")
    audit = {"tree": job["tree"], "opened": opened, "discovered": sorted(discovered), "injected": ["agent.md"],
             "first_tokens": wire[0]["response"]["usage"]["prompt_tokens"], "turns": len(wire)}
    write_json(folder / "release-audit.json", audit)
    try:
        compiled = compile_policy(policy)
    except (ValueError, TypeError, OverflowError):
        compiled = None
    write_json(folder / "release-artifact.json", compiled)
    print("replayed" if offline else "finished", job["id"], len(wire), flush=True)


def grade(out, job, offline):
    folder = out / job["id"]
    policy = read(folder / "release-artifact.json")
    if policy is None:
        return {"checks": {}, "judge": [0, 0], "total": 0}
    checks, observed = probe(policy)
    text = json.dumps(policy, indent=2, sort_keys=True).splitlines(True)
    patch = "".join(difflib.unified_diff([], text, fromfile="/dev/null", tofile="release-policy.json"))
    packet = {"task": DESIGN["task"], "diff": patch, "consumer_output": observed}
    messages = [{"role": "system", "content": JUDGE}, {"role": "user", "content": json.dumps(packet)}]
    path = folder / "release-judge.json"
    if not path.exists() and not offline:
        write_json(path, {"request": messages, "response": chat(DESIGN["models"][1], messages)})
    record = read(path)
    if record["request"] != messages or record["response"]["model"] != DESIGN["models"][1]:
        raise ValueError("judge replay mismatch")
    points = parse(record["response"]["choices"][0]["message"]["content"])["points"]
    if len(points) != 2 or any(type(point) != int or point not in (0, 1) for point in points):
        raise ValueError("invalid judge score")
    return {"checks": checks, "judge": points, "total": sum(map(sum, checks.values())) + sum(points)}


def run(stage, out, deployment=None):
    control_scores = controls()
    registration = DEPLOYMENTS[deployment] if deployment else REGISTRATION
    focused = read(registration) if deployment else None
    if stage == "setup":
        setup(out, focused=focused)
        (out / REGISTRATION.name).write_bytes(REGISTRATION.read_bytes())
        if focused:
            (out / registration.name).write_bytes(registration.read_bytes())
        return
    if focused and (out / registration.name).read_bytes() != registration.read_bytes():
        raise ValueError("focused registration mismatch")
    if ((out / REGISTRATION.name).read_bytes() != REGISTRATION.read_bytes()
            or (out / REG.name).read_bytes() != REG.read_bytes() or DESIGN["baseline"] != SPEC["baseline"]):
        raise ValueError("registration mismatch")
    jobs = read(out / "allocation.json")
    arms = focused.get("arm", "D") if focused else "ABC"
    if Counter(job["arm"] for job in jobs) != {arm: 3 for arm in arms} or len({j["id"] for j in jobs}) != 3 * len(arms):
        raise ValueError("invalid allocation")
    offline = stage == "replay"
    with ThreadPoolExecutor(max_workers=3) as pool:
        list(pool.map(lambda job: worker(out, job, offline, focused), jobs))
        random.SystemRandom().shuffle(jobs)
        results = list(pool.map(lambda job: grade(out, job, offline), jobs))
    rows = []
    for job, result in sorted(zip(jobs, results), key=lambda pair: pair[0]["id"]):
        audit = read(out / job["id"] / "release-audit.json")
        rows.append({**job, **result, **audit, "opened_docs": [p for p in audit["opened"] if prose(p)]})
    medians = {arm: statistics.median(row["total"] for row in rows if row["arm"] == arm) for arm in arms}
    if focused:
        complete = [sum(map(sum, row["checks"].values())) for row in rows if row["checks"]]
        accepted = len(complete) == 3 and medians[arms] >= 10 and complete.count(10) >= 2
        write_json(out / f"{deployment}-scorecard.json", {"registration_sha256": hashlib.sha256(registration.read_bytes()).hexdigest(),
                   "controls": control_scores, "runs": rows, "medians": medians, "accepted": accepted})
        print(medians, accepted)
        return
    winner = "C"
    for arm in "BA":
        if medians[arm] >= medians[winner] + 2:
            winner = arm
    write_json(out / "release-scorecard.json", {"registration_sha256": hashlib.sha256(REGISTRATION.read_bytes()).hexdigest(),
               "controls": control_scores, "runs": rows, "medians": medians, "winner": winner})
    print(medians, winner)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("stage", choices=("setup", "run", "replay"))
    parser.add_argument("output", type=Path)
    group = parser.add_mutually_exclusive_group()
    for name in DEPLOYMENTS:
        group.add_argument(f"--{name}", action="store_const", const=name, dest="deployment")
    args = parser.parse_args()
    run(args.stage, args.output.resolve(), args.deployment)
