"""Verify recorded model inputs, submissions and scores offline in reconstructed checkouts."""

import argparse
import hashlib
import json
from pathlib import Path
import tarfile
import tempfile

from grade import check_blind, replay
from release_trial import DEPLOYMENTS, REGISTRATION, run
from trial import REG, SPEC, TARGET, parse, setup, write_json


def replay_archive(task, out):
    release = task != "encoder"
    registration = DEPLOYMENTS.get(task)
    prefix = task + "-" if release else ""
    report = REG.parent
    hashes = json.loads((report / (prefix + "receipt-hashes.json")).read_bytes())
    with tarfile.open(report / (prefix + "replicates.tar.gz")) as archive:
        def member(name):
            data = archive.extractfile(name).read()
            if hashlib.sha256(data).hexdigest() != hashes[name]:
                raise ValueError(f"receipt mismatch for {name}")
            return data

        if sorted(hashes) != sorted(archive.getnames()):
            raise ValueError("archive membership mismatch")
        for name in hashes:
            member(name)
        jobs = json.loads(member("allocation.json"))
        focus = json.loads(member(registration.name)) if registration else None
        if registration and member(registration.name) != registration.read_bytes():
            raise ValueError("unexpected focused registration")
        setup(out, allocation=jobs, focused=focus)
        if registration:
            (out / registration.name).write_bytes(member(registration.name))
        if member(REG.name) != REG.read_bytes():
            raise ValueError("registration mismatch")
        if release:
            (out / REGISTRATION.name).write_bytes(member(REGISTRATION.name))
        scores = json.loads((report / (prefix + "scorecard.json")).read_bytes())
        rows = {row["id"]: row for row in scores["runs"]}
        for job in jobs:
            token = job["id"]
            folder = out / token
            if release:
                for filename in ("release-wire.json", "release-judge.json"):
                    name = f"{token}/{filename}"
                    if name in hashes:
                        (folder / filename).write_bytes(member(name))
                continue
            for filename in ("wire.json", "worker.json"):
                (folder / filename).write_bytes(member(f"{token}/{filename}"))
            wire = json.loads((folder / "wire.json").read_bytes())
            if json.loads((folder / "worker.json").read_bytes())["submitted"]:
                source = parse(wire[-1]["response"]["choices"][0]["message"]["content"])["source"]
                (folder / "repo" / TARGET).write_text(source)
            audit = replay(folder, job["tree"], job["arm"])
            if audit != json.loads(member(f"{token}/audit.json")):
                raise ValueError(f"file access differs for {token}")
            packet = json.loads(member(f"{token}/packet.json"))
            checks = json.loads(member(f"{token}/probes.json"))["checks"]
            judged = json.loads(member(f"{token}/judge.json"))
            if packet:
                check_blind(packet, [candidate[key] for candidate in jobs for key in ("id", "commit")])
                judge = json.loads(member(f"{token}/judge-wire.json"))
                if (json.loads(judge["request"][1]["content"]) != packet or judge["response"]["model"] != SPEC["judge"]
                        or parse(judge["response"]["choices"][0]["message"]["content"]) != judged):
                    raise ValueError(f"judge packet differs for {token}")
            if rows[token]["total"] != sum(checks) + sum(judged["points"]):
                raise ValueError(f"recorded score differs for {token}")
        if release:
            write_json(out / "allocation.json", jobs)
            run("replay", out, task if registration else None)
            if json.loads((out / (prefix + "scorecard.json")).read_bytes()) != scores:
                raise ValueError("replayed release scorecard differs")
            for job in jobs:
                for name in ("release-audit.json", "release-artifact.json"):
                    if (out / job["id"] / name).read_bytes() != member(f"{job['id']}/{name}"):
                        raise ValueError("reconstructed release evidence differs")
    print(f"Verified {len(hashes)} receipts and {len(jobs)} archived runs")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("task", choices=("encoder", "release", *DEPLOYMENTS))
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as temporary:
        replay_archive(args.task, Path(temporary))
