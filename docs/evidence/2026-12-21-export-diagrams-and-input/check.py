"""Recompute the numeric evidence and check runtime controls from the repository root."""

from collections import Counter
import gzip
from hashlib import sha256
import json
from pathlib import Path
import runpy
from statistics import median
import subprocess
import sys


HERE = Path(__file__).resolve().parent
PRIOR = HERE.parent / "2026-12-20-export-render-and-typing"


def require(value, note):
    if not value:
        raise ValueError(note)


def load(path):
    return json.loads(path.read_bytes())


def table(path, name, *args):
    output = subprocess.check_output([sys.executable, "-B", str(HERE / path), *args])
    require(output == (HERE / name).read_bytes(), f"Different {name}")
    print(name, len(output.splitlines()) - 1, "rows")


def typing():
    audit = runpy.run_path(str(PRIOR / "audit-typing.py"))["audit"]
    workload = load(PRIOR / "e9-candidate.json")["workloadFilesSHA256"]
    for path, expected in workload.items():
        require(sha256(Path(path).read_bytes()).hexdigest() == expected, f"Changed workload at {path}")
    groups = {f"{scope}.{kind}" for scope in ["sameDocument", "secondDocument"] for kind in ["html", "pdf"]}
    directory = HERE / "typing"
    names = {p.stem for p in directory.glob("*.json")}
    require(names >= {"candidate", "integrated"}, "Missing typing run")
    for name in sorted(names):
        raw = gzip.decompress((directory / (name + ".log.gz")).read_bytes())
        receipt = load(directory / (name + ".json"))
        require(sha256(raw).hexdigest() == receipt["recordsSHA256"], "Raw timing digest mismatch")
        require(receipt["workloadFilesSHA256"] == workload, "Changed typing workload")
        require(receipt["entryLoad"] <= receipt["maxLoad"] == 6, "Unexpected load admission")
        measured = audit(raw)
        require(measured == receipt["audit"] and set(measured) == groups, "Different E9 result")
        require(all(x["activeRounds"] == 16 for x in measured.values()), "Incomplete E9 rounds")
        passed = all(all(r["gates"]) for r in measured.values())
        require(passed == (receipt["exitCode"] == 0), "E9 exit disagrees with individual gates")
        print(name, {key: value["gates"] for key, value in measured.items()})


def publication():
    prior = load(PRIOR / "publication.json")
    followup = load(HERE / "runtime/publication.json")
    patch = gzip.decompress((HERE / "runtime/publication.patch.gz").read_bytes())
    require(sha256(patch).hexdigest() == followup["patch"], "Publication instrumentation differs")
    require([r["order"] for r in followup["records"]] == ["PHHP", "HPPH", "HPPH", "PHHP",
                                                         "HPPH", "PHHP", "PHHP", "HPPH"], "Order")
    for label, records in [("previous", prior["launches"]), ("follow-up", followup["records"])]:
        first = {"html": [], "pdf": []}
        for i, record in enumerate(records, 1):
            require(record["index"] == i and len(record["rows"]) == 4, "Missing launch or export")
            for kind, row in zip(record["order"], record["rows"], strict=True):
                require(row["product"] == ("pdf" if kind == "P" else "html") and row["omissions"] == 160
                        and row["bytes"] > 0, "Wrong output")
                t = row["offsetsNanoseconds"]
                require(len(t) == 18 and t[0] == 0 and sorted(t) == t, "Bad offsets")
                for name, (start, end) in prior["offsetIndices"].items():
                    require(abs((t[end] - t[start]) / 1e6 - row[name]) < 1e-6, f"Wrong interval {name}")
            item = record["rows"][0]
            first[item["product"]].append(item["outerWriter"])
        print(label, "first writer median and max in ms",
              {key: [median(t), max(t)] for key, t in first.items()})


def slow(data):
    samples = data["runs"]
    require([r.get("refusal") for r in samples] == [None, None, "stale-or-missing-render", "timeout"],
            "Different renderer result")
    require(all(r["version"] == 11 and r["bytes"] > 0 and r["timing"] is None for r in samples[:2]),
            "Valid late completion lost")
    require(all(r["bytes"] == 0 for r in samples[2:]), "Unverified bytes")
    require(samples[-1]["elapsedSeconds"] >= 15, "Early timeout")


def diagrams(data, total):
    cases = data["cases"]
    runs = data["runs"]
    require(len(cases) == len(runs) == total, "Missing diagram case")
    fixture = runpy.run_path(str(PRIOR / "diagrams.py"))["source"]
    groups = Counter()
    pdfs = []
    for i, (case, run) in enumerate(zip(cases, runs), 1):
        count = run["diagrams"]
        product = run["product"]
        groups[count, product] += 1
        require(case == f"{count}:{product}:{run['theme']}", "Different diagram fixture")
        require(run["sourceSHA256"] == sha256(fixture(count)).hexdigest(), "Different fixture bytes")
        require(run["outcome"] == "ready" and run["completedVersion"] == 11 and run["omissions"] == 0,
                "Incomplete diagrams")
        if "renderSeconds" in run:
            require(0 < run["renderSeconds"] < 15, "Out-of-budget render")
        if product == "pdf":
            pdfs.append((i, count, run["theme"]))
    expected = [160] if total == 2 else [160, 320, 400]
    require(set(groups) == {(n, fmt) for n in expected for fmt in ("html", "pdf")}, "Missing size or format")
    pages = []
    for (i, count, theme), item in zip(pdfs, data["paint"], strict=True):
        require((item["case"], item["diagrams"], item["theme"]) == (i, count, theme), "Wrong raster case")
        require(sum(p["boxes"] for p in item["pages"]) == 3 * count, "Lost nodes")
        require(sum(p["connectors"] for p in item["pages"]) == 2 * count, "Lost links")
        pages.extend(item["pages"])
    require(all(min(p["bottomClearance"], p["topClearance"], p["minRowGap"]) > 0 for p in pages),
            "Overlapping or clipped rows")
    print("Verified", total, "export records and", len(pages), "page records")


def compare_artifacts(products):
    """Match complete HTML and rendered pixels across products, including every repeated case."""
    seen = Counter()
    expected = {}
    for result in products:
        require(result["preview"] == products[0]["preview"], "Preview resources differ")
        pages = {x["case"]: tuple(page["rgbSHA256"] for page in x["pages"]) for x in result["paint"]}
        for i, (case, run) in enumerate(zip(result["cases"], result["runs"], strict=True), 1):
            digest = pages[i] if run["product"] == "pdf" else (run["artifactSHA256"],)
            require(digest and all(len(item) == 64 for item in digest), "Missing artifact digest")
            require(expected.setdefault(case, digest) == digest, f"Different exported contents for {case}")
            seen[case] += 1
    require(len(seen) == 8 and min(seen.values()) >= 2, "Missing cross-build coverage")
    print("Identical HTML or page RGB for", sum(seen.values()), "artifacts in", len(seen), "cases")


def runtime():
    products = []
    for name, count in [("integrated", 10), ("universal", 12)]:
        root = HERE / "runtime" / name
        checks = load(root / "checks.json")
        tool = checks["products"]["PlainsongPDFRenderer"]
        require(all(c["sha256"] == tool for key, c in checks.items() if key not in ("activation", "products")),
                "Different helper")
        activity = checks["activation"]
        require(activity["renderer"] == tool and all(x["registered"] and not x["unexpected"]
                for x in activity["observations"]), "Unexpected activation policy")
        require(checks["offline"]["runs"][0]["rendererConnections"] == 0, "Unexpected network")
        require(0 < checks["parent-exit"]["runs"][0]["parentExitToReapMs"] < 5000, "Parent death check")
        slow(checks["slow-render"])
        results = load(root / "diagrams.json")
        products.append(results)
        require(checks["products"]["bundle.js"] == results["preview"]["bundle.js"], "Page mismatch")
        diagrams(results, count)
        if name == "integrated":
            duplicate = load(root / "mixed.json")
            require(duplicate["renderer"] == tool and duplicate["preview"] == results["preview"], "Different page")
            expected = [(kind, fmt) for kind in ("markdown", "mdx") for fmt in ("html", "pdf")]
            for run, pair in zip(duplicate["runs"], expected, strict=True):
                require((run["kind"], run["product"]) == pair and run["bytes"] > 0, "Lost mixed case")
                if run["product"] == "html":
                    require(run["uniqueRoots"] == 128 and run["errorIndex"] == 64, "Incorrect SVG or error")
                else:
                    require(run["labels"] == 256 and run["pages"] == 2, "Lost diagram text")
    translated = load(HERE / "runtime/universal/translated.json")
    require(translated["renderer"] == translated["slow"]["sha256"] == translated["profile"]["sha256"],
            "Different translated slices")
    slow(translated["slow"])
    diagrams(translated["diagrams"], 2)
    compare_artifacts([*products, translated["diagrams"]])


def main():
    table("probe/report.py", "probe/summary.tsv")
    table("diagnostics/report.py", "diagnostics/summary.tsv")
    table("diagnostics/windows.py", "diagnostics/windows.tsv")
    table("diagnostics/windows.py", "diagnostics/shutdown.tsv", "shutdown")
    table("diagnostics/teardown.py", "diagnostics/teardown.tsv")
    table("diagnostics/cores.py", "diagnostics/cores.tsv")
    for args in [["--pilot"], []]:
        subprocess.run([sys.executable, "-B", str(HERE / "comparison/report.py"), *args], check=True)
    table("comparison/overruns.py", "comparison/overruns.tsv")
    table("comparison/horizon.py", "comparison/horizon.tsv")
    table("comparison/phases.py", "comparison/phases.tsv")
    table("comparison/directions.py", "comparison/directions.tsv")
    typing()
    publication()
    runtime()


if __name__ == "__main__":
    main()
