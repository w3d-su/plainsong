"""Recompute the typing comparison by host role from the archived records. Starts no app.

usage: report.py formal       the judge fixed before the run, on the 80 launches. Exits 1 if a primary check fails.
       report.py exploratory  the same judge on 13 earlier launches of an older candidate, paired by order
       report.py followup     calculations chosen after the result was known
       report.py archive      work per key and waits at the renderer's exit in the December 21 records
       report.py e9           audit of the two Release E9 runs in typing/
"""
import contextlib
import gzip
import hashlib
import io
import json
from math import ceil
from pathlib import Path
import random
import re
import runpy
from statistics import mean, median
import sys
import tempfile

HERE = Path(__file__).resolve().parent
PARSER = HERE.parent / "2026-12-15-pdf-export-input/compare.py"
EARLIER = HERE.parent / "2026-12-21-export-diagrams-and-input"
SEED, DRAWS, LIMIT = 396, 10_000, 16
ROLES = {"focal": 1, "asis": 4}
WINDOWS = ((0, 160), (160, 320), (320, 480), (480, 10_000))


def p95(values):
    return sorted(values)[ceil(.95 * len(values)) - 1]


def late(values):
    return sum(value >= LIMIT for value in values)


def blocked(key):
    """Time inside the key handler without CPU. For Return this includes the cursor call."""
    return key["handler"] - key["handlerCPU"]


def exit_waits(keys):
    waits = [blocked(k) for k in keys]
    return (f"n {len(keys):2}  blocked >=4 ms {sum(w >= 4 for w in waits):2}  longest {max(waits, default=0):5.2f}"
            f"  >=16 ms {late([k['total'] for k in keys]):2}"
            f"  only because of that wait {sum(k['total'] >= LIMIT > k['total'] - blocked(k) for k in keys):2}"
            f"  only because it started late {sum(k['total'] >= LIMIT > k['total'] - k['wait'] for k in keys):2}")


def bootstrap(statistic, *groups):
    """95% interval of a statistic, resampling whole launch pairs within each group."""
    rng = random.Random(SEED)
    draws = sorted(statistic(*[rng.choices(group, k=len(group)) for group in groups]) for _ in range(DRAWS))
    return draws[int(.025 * DRAWS)], draws[int(.975 * DRAWS) - 1]


def change(rows, average=median):
    """Candidate minus main, for the median or mean of the pooled keys."""
    return average([x for row in rows for x in row[1]]) - average([x for row in rows for x in row[0]])


def differences(rows):
    """Medians and means of the pooled keys with their intervals, late keys and the pairs in which the candidate was slower."""
    a, b = ([x for row in rows for x in row[i]] for i in (0, 1))
    cells = []
    for name, average in (("median", median), ("mean", mean)):
        low, high = bootstrap(lambda drawn: change(drawn, average), rows)
        cells.append(f"{name} {average(a):.3f} -> {average(b):.3f} ({change(rows, average):+.3f}, 95% {low:+.3f} to {high:+.3f})")
    both = [row for row in rows if row[0] and row[1]]
    return (f"n {len(a)}/{len(b)}  " + "  ".join(cells) + f"  >=16 {late(a)} -> {late(b)}"
            f"  slower pairs {sum(median(y) > median(x) for x, y in both)}/{len(both)}")


def window(low, high):
    return f"{low}-{high if high < 10_000 else 'end'} ms"


@contextlib.contextmanager
def parser():
    """The analysis pinned at d3eb8a82, prepared the way the December 15 comparison prepares it."""
    with tempfile.TemporaryDirectory() as temp:
        _, replay = runpy.run_path(str(PARSER))["load_harness"](Path(temp))
        import analyze
        yield Path(temp), analyze, replay


def judge(archive, *options):
    """Run the locked judge. Its exit status passes through. Only spaces at line ends are dropped."""
    printed = io.StringIO()
    try:
        with parser() as (temp, *_), contextlib.redirect_stdout(printed):
            (temp / "launches.jsonl").write_bytes(gzip.decompress((HERE / archive).read_bytes()))
            sys.argv = ["judge.py", str(temp), *options]
            runpy.run_path(str(HERE / "judge.py"), run_name="__main__")
    finally:
        print(*(line.rstrip() for line in printed.getvalue().splitlines()), sep="\n")


def warm_up(rows):
    """The 24 recorded warm-up keys, index 2 to 25. Only these have instructions and cycles per core type."""
    keys = []
    for row in rows:
        if row.startswith("paced return "):
            action, index, *fields = row.split()[2:]
            v = list(map(float, fields))
            keys.append(dict(action={"insert": "return", "delete": "backspace"}[action], index=int(index), blocked=v[2] - v[3], cpu=v[4],
                             instructions=v[6] + v[9], performance=v[7] + v[10], efficiency=v[8] + v[11]))
    return keys


def load():
    """Adjacent launches of the formal run as (main, candidate) pairs per role."""
    launches = []
    with parser() as (_, analyze, *_), gzip.open(HERE / "launches.jsonl.gz", "rt") as stream:
        for line in stream:
            record = json.loads(line)
            _, _, keys, exports = analyze.parse(record["rows"], record["arm"], False)
            launches.append(dict(
                {name: record[name] for name in ("n", "arm", "role", "roles", "load")}, warm=warm_up(record["rows"]),
                **{label: [k for k in keys if k["label"] == label] for label in ("idle", "pdf", "html")},
                finish={label: exports[label + "-keys"]["finish"] for label in ("pdf", "html")},
                alone={label: exports[label]["finish"] for label in ("pdf", "html")}))
    assert [launch["n"] for launch in launches] == list(range(1, 81))
    pairs = {role: [] for role in ROLES}
    for first, second in zip(launches[::2], launches[1::2]):
        main, candidate = sorted((first, second), key=lambda launch: launch["arm"])
        assert (main["arm"], candidate["arm"], main["role"]) == ("main", "pdf", candidate["role"])
        pairs[main["role"]].append((main, candidate))
    return pairs


def after(launch, low=160, high=600):
    """Short PDF keys due in a window after this launch's own export finished, the windows of judge.py."""
    return [k for k in launch["pdf"] if low <= k["deadline"] - launch["finish"]["pdf"] < high]


def both_done(pair, product="pdf"):
    """Keys at the positions both launches typed that were due after both exports finished, the rule of check 2."""
    end = max(launch["finish"][product] for launch in pair)
    typed = 32 if product == "pdf" else min(len(launch[product]) for launch in pair)
    return [[k for k in launch[product][:typed] if k["index"] >= 2 and k["deadline"] >= end] for launch in pair]


def followup():
    pairs = load()

    print("Host role, polled every 25 ms from the moment the host appeared until it exited")
    for role, group in pairs.items():
        since, sets = [], []
        for launch in (launch for pair in group for launch in pair):
            *steps, last = launch["roles"]
            seen = [tuple(map(int, re.fullmatch(r"role (\d+) at (\d+) ms", step).groups())) for step in steps]
            # Every change is logged, so this also proves that no later change was seen.
            assert [value for value, _ in seen] == ([4, 1] if role == "focal" else [4]) and last.endswith(f"final {ROLES[role]}")
            since.append(seen[-1][1])
            sets.append(int(re.search(r"sets (\d+)", last)[1]))
        print(f"  {role:5} {len(since)} launches in role {ROLES[role]}, reached after at most {max(since)} ms and never left;"
              f" set {min(sets)}-{max(sets)} times per launch")

    print("\nThe 24 recorded warm-up keys of each launch, with the main thread's counters per core type")
    for role, group in pairs.items():
        for name, launches in (("main", [a for a, _ in group]), ("candidate", [b for _, b in group]), ("both", [x for pair in group for x in pair])):
            keys = [k for launch in launches for k in launch["warm"]]
            print(f"  {role:5} {name:9} n {len(keys):4}  mostly on efficiency cores {sum(k['efficiency'] > k['performance'] for k in keys):3}"
                  f"  instructions {median(k['instructions'] for k in keys) / 1e6:.1f} M  CPU {median(k['cpu'] for k in keys):.2f} ms")

    print("\nEnd of each export, medians in ms from its start, main -> candidate")
    for role, group in pairs.items():
        cells = [f"{title} {median(a[part][label] for a, _ in group):.0f} -> {median(b[part][label] for _, b in group):.0f}"
                 for label in ("pdf", "html") for part, title in (("finish", label + " with typing"), ("alone", "without"))]
        print(f"  {role:5} " + "  ".join(cells))

    print("\nThe first 600 ms after each own finish of the short PDF")
    for role, group in pairs.items():
        print(f"  {role:5} " + differences([[[k["total"] for k in after(launch, 0)] for launch in pair] for pair in group]))

    print("\nTyping after the HTML export. The probe types 32 keys and goes on only while the export runs")
    for role, group in pairs.items():
        for arm, name in enumerate(("main", "candidate")):
            since = [k["deadline"] - pair[arm]["finish"]["html"] for pair in group for k in pair[arm]["html"]]
            print(f"  {role:5} {name:9} due after the own finish {sum(t >= 0 for t in since):3}, 160 ms or more after it {sum(t >= 160 for t in since):3},"
                  f" 320 ms or more {sum(t >= 320 for t in since):2}, the last one {max(since):.0f} ms after it")
    # Only 4 of the 8 asis pairs have such keys, too few to resample.
    print("  focal, the rule of check 2: " + differences([[[k["total"] for k in keys] for keys in both_done(pair, "html")] for pair in pairs["focal"]]))

    print("\nWhere the keys of check 2 fall. Median time since the own export ended, main and candidate")
    for role, group in pairs.items():
        since = [[k["deadline"] - pair[arm]["finish"]["pdf"] for pair in group for k in both_done(pair)[arm]] for arm in (0, 1)]
        print(f"  {role:5} n {len(since[0])}/{len(since[1])}  {median(since[0]):.0f} and {median(since[1]):.0f} ms")

    print("\nMedian change from main to the candidate in each role, and how much the roles differ")
    for title, pick in (("160-600 ms after each own finish", lambda pair: [after(launch) for launch in pair]),
                        ("after both finished", both_done)):
        rows = {role: [[[k["total"] for k in keys] for keys in pick(pair)] for pair in group] for role, group in pairs.items()}
        low, high = bootstrap(lambda a, b: change(a) - change(b), rows["asis"], rows["focal"])
        print(f"  {title:33} asis {change(rows['asis']):+.3f}  focal {change(rows['focal']):+.3f}"
              f"  difference {change(rows['asis']) - change(rows['focal']):+.3f} (95% {low:+.3f} to {high:+.3f})")

    print("\nWhere the time of a key goes, 160-600 ms after each own finish. Medians in ms, main -> candidate")
    for role, group in pairs.items():
        keys = [[k for pair in group for k in after(pair[arm])] for arm in (0, 1)]
        parts = {"due to display": lambda k: k["total"], "waiting to start": lambda k: k["wait"],
                 "CPU": lambda k: k["cpu"], "off the CPU": lambda k: k["display"] - k["cpu"]}
        print(f"  {role:5} n {len(keys[0])}/{len(keys[1])}  "
              + "  ".join(f"{name} {median(map(part, keys[0])):.3f} -> {median(map(part, keys[1])):.3f}" for name, part in parts.items()))
        print("        change of the means  " + "  ".join(f"{name} {mean(map(part, keys[1])) - mean(map(part, keys[0])):+.2f}" for name, part in parts.items()))

    print("\nKeys after the short PDF against the same positions typed with no export in the same launch")
    for role, group in pairs.items():
        for arm, name in enumerate(("main", "candidate")):
            for title, keep in (("160-600 ms", after), ("all later", lambda launch: after(launch, 0, 10_000))):
                keys = [(pair[arm]["idle"], [k for k in keep(pair[arm]) if k["index"] < 32]) for pair in group]
                rows = [([idle[k["index"]]["total"] for k in later], [k["total"] for k in later]) for idle, later in keys]
                low, high = bootstrap(change, rows)
                idle, typed = ([x for row in rows for x in row[i]] for i in (0, 1))
                print(f"  {role:5} {name:9} {title:10} n {len(typed):3}  {median(idle):6.3f} -> {median(typed):6.3f}"
                      f" ({change(rows):+.3f}, 95% {low:+.3f} to {high:+.3f})  p95 {p95(idle):.2f} -> {p95(typed):.2f}  >=16 {late(idle)} -> {late(typed)}")

    print("\nReturn keys due within 40 ms of the end of an export. Each build ran 32 exports per format in focal and 8 in asis")
    for product in ("pdf", "html"):
        for role in (*ROLES, "both"):
            for arm, name in enumerate(("main", "candidate")):
                keys = [k for r, group in pairs.items() if role in (r, "both") for pair in group for k in pair[arm][product]
                        if k["action"] == "return" and abs(k["deadline"] - pair[arm]["finish"][product]) <= 40]
                print(f"  {product:4} {role:5} {name:9} {exit_waits(keys)}")

    print("\nEvery scheduled key from index 2 whose handler was blocked for 10 ms or more, and the longest wait of each build, both roles")
    longest = {}
    for role, group in pairs.items():
        for launch in (launch for pair in group for launch in pair):
            for k in (k for label in ("idle", "pdf", "html") for k in launch[label] if k["index"] >= 2):
                name = "main" if launch["arm"] == "main" else "candidate"
                longest[name, k["action"]] = max(longest.get((name, k["action"]), 0), blocked(k))
                if blocked(k) >= 10:
                    where = "with no export" if k["label"] == "idle" else f"due {k['deadline'] - launch['finish'][k['label']]:+5.0f} from the finish"
                    print(f"  {role:5} {name:9} launch {launch['n']:2} {k['label']:4} {k['action']} blocked {blocked(k):5.2f}  total {k['total']:5.1f}  {where}")
    print("  longest: " + ", ".join(f"{name} {action} {value:.2f}" for (name, action), value in sorted(longest.items())))
    print("The same wait of every key typed with no export, by its place in the launch")
    for arm, name in enumerate(("main", "candidate")):
        launches = [pair[arm] for group in pairs.values() for pair in group]
        for action in ("return", "backspace"):
            for title, waits in (("warm-up, first 5 recorded", [k["blocked"] for x in launches for k in x["warm"] if k["action"] == action and k["index"] < 12]),
                                 ("warm-up, later", [k["blocked"] for x in launches for k in x["warm"] if k["action"] == action and k["index"] >= 12]),
                                 ("scheduled", [blocked(k) for x in launches for k in x["idle"] if k["action"] == action])):
                print(f"  {name:9} {action:9} {title:25} n {len(waits):3}  blocked >=10 ms {sum(w >= 10 for w in waits):2}  longest {max(waits):6.2f}")

    print("\nThe first Return of each short PDF export on the candidate, ms, with the part blocked in the handler")
    with parser() as (_, analyze, _), gzip.open(HERE / "exploratory.jsonl.gz", "rt") as stream:
        for record in map(json.loads, stream):
            if record["arm"] == "pdf":
                first = next(k for k in analyze.parse(record["rows"], "pdf", False)[2] if k["label"] == "pdf")
                print(f"  exploratory launch {record['n']:2} {record['role']:5} {first['total']:5.2f} ({blocked(first):5.2f})")
    firsts = [pair[1]["pdf"][0] for group in pairs.values() for pair in group]
    print(f"  this run: n {len(firsts)}  longest {max(k['total'] for k in firsts):.2f}  longest part blocked {max(map(blocked, firsts)):.2f}")

    print("\nEvery candidate key from index 2 that reached 16 ms in the focal role, ms")
    for _, launch in pairs["focal"]:
        for product in ("pdf", "html"):
            for k in launch[product][2:32] if product == "pdf" else launch[product][2:]:
                if k["total"] >= LIMIT:
                    print(f"  launch {launch['n']:2} {product:4} {k['action']:9} due {k['deadline'] - launch['finish'][product]:+6.0f} from the finish"
                          f"  total {k['total']:5.1f} = waited to start {k['wait']:4.1f} + CPU {k['cpu']:4.1f} + off the CPU {k['display'] - k['cpu']:4.1f}"
                          f" (in the handler {blocked(k):4.1f})  load {launch['load']:.1f}")

    print("\nWould checks 1 and 2 have failed with a constant delay added to every candidate key after its export?")
    group = pairs["focal"]
    for number, pick in ((1, lambda pair: [launch["pdf"][2:32] for launch in pair]), (2, both_done)):
        totals = [[k["total"] for pair in group for k in pick(pair)[arm]] for arm in (0, 1)]
        allowed = max(n for n in range(len(totals[1]) + 1) if n / len(totals[1]) - late(totals[0]) / len(totals[0]) <= .01)
        print(f"  check {number} allows {allowed} of {len(totals[1])} candidate keys at or above 16 ms, with {late(totals[0])} on main and {late(totals[1])} seen")
        for added in (0, 1, 1.5, 2, 4):
            rows = [([k["total"] for k in a], [k["total"] + added * (k["deadline"] >= pair[1]["finish"]["pdf"]) for k in b])
                    for pair, (a, b) in ((pair, pick(pair)) for pair in group)]
            _, high = bootstrap(change, rows)
            a, b = ([x for row in rows for x in row[i]] for i in (0, 1))
            share = 100 * (late(b) / len(b) - late(a) / len(a))
            print(f"  check {number}, {added:3} ms added: upper bound {high:+.3f} ms, share at or above 16 ms {share:+.2f} points"
                  f"  {'passes' if high <= 1 and share <= 1 else 'FAILS'}")
    print("The same for check 2 with the delay only on keys due 160-480 ms after the candidate's export")
    for added in (1, 2, 3, 4):
        rows = [([k["total"] for k in a], [k["total"] + added * (160 <= k["deadline"] - pair[1]["finish"]["pdf"] < 480) for k in b])
                for pair, (a, b) in ((pair, both_done(pair)) for pair in group)]
        _, high = bootstrap(change, rows)
        a, b = ([x for row in rows for x in row[i]] for i in (0, 1))
        share = 100 * (late(b) / len(b) - late(a) / len(a))
        print(f"  check 2, {added:3} ms added: upper bound {high:+.3f} ms, share at or above 16 ms {share:+.2f} points"
              f"  {'passes' if high <= 1 and share <= 1 else 'FAILS'}")
    print("Median by time since the own export ended, main -> candidate")
    for role, launches in pairs.items():
        cells = []
        for limits in WINDOWS:
            keys = [[k["total"] for pair in launches for k in after(pair[arm], *limits)] for arm in (0, 1)]
            cells.append(f"{window(*limits)} {median(keys[0]):.3f} -> {median(keys[1]):.3f}")
        print(f"  {role:5} " + "  ".join(cells))


def archive():
    print("December 21 standalone app, 8 launches per row. Keys from index 2. Medians")
    idle, typed = {}, {}
    for run in json.loads(gzip.decompress((EARLIER / "foreground/events.json.gz").read_bytes())):
        for e in (e for e in run["data"]["events"] if e["index"] >= 2):
            if e["phase"] == "idle":
                idle.setdefault(run["mode"], []).append(e)
            else:
                typed.setdefault(run["mode"], []).append((e["deadline"] - run["data"]["finish"], e))
    names = {"main-front": "in front, main", "pdf-front": "in front, candidate", "main-back": "behind, main", "pdf-back": "behind, candidate"}
    for part in ("no export", "160-600 ms after"):
        for mode, name in names.items():
            keys = idle[mode] if part == "no export" else [e for due, e in typed[mode] if 160 <= due < 600]
            print(f"  {part:16} {name:20} n {len(keys):3}  instructions {median(e['instructions'] for e in keys) / 1e6:5.2f} M"
                  f"  CPU {median(e['cpu'] for e in keys):6.3f} ms  mostly on efficiency cores {sum(e['e'] > e['p'] for e in keys):3}"
                  f"  due to display {median(e['displayed'] - e['deadline'] for e in keys):6.3f} ms")
    print("Keys mostly on efficiency cores, by time since the export ended")
    for mode, name in names.items():
        cells = []
        for low, high in WINDOWS:
            keys = [e for due, e in typed[mode] if low <= due < high]
            cells.append(f"{window(low, high)} {sum(e['e'] > e['p'] for e in keys):2} of {len(keys)}")
        print(f"  {name:20} " + "  ".join(cells))

    print("\nDecember 21 comparisons with main, host left alone, 32 launches per arm each")
    print("Return keys due within 40 ms of the end of an export")
    pooled, idle = {}, []
    with parser() as (*_, replay):
        for name in ("comparison", "comparison2"):
            module = runpy.run_path(str(EARLIER / name / "report.py"))
            compare, paired = (runpy.run_path(str(module[key])) for key in ("COMPARE", "PAIRED"))
            for series in (series for series in module["ORDER"] if series.startswith("short-")):
                for number, (arm, launch) in enumerate(paired["read"](EARLIER / name / series, compare, replay)[1], 1):
                    idle += [(name, series, number, "main" if arm == "main" else "candidate", k) for k in launch[2]
                             if k["label"] == "idle" and k["index"] >= 2 and blocked(k) >= 10]
                    for product in ("pdf", "html"):
                        keys = [k for k in launch[2] if k["label"] == product and k["index"] >= 2 and k["action"] == "return"
                                and abs(k["deadline"] - launch[3][product + "-keys"]["finish"]) <= 40]
                        for group in (name, "both"):
                            pooled.setdefault((group, product, "main" if arm == "main" else "candidate"), []).extend(keys)
    for (group, product, arm), keys in sorted(pooled.items(), key=lambda item: (item[0][0] == "both", item[0][0], item[0][1] == "html", item[0][2] != "main")):
        print(f"  {group:11} {product:4} {arm:9} {exit_waits(keys)}")
    print("Keys typed with no export, from index 2, whose handler was blocked for 10 ms or more")
    for name, series, number, arm, k in idle:
        print(f"  {name} {series} launch {number} {arm} {k['action']} blocked {blocked(k):.2f}  total {k['total']:.1f}")


def still_passes(records, result, added):
    """G1 and G2 of the E9 proposal with a constant added to every key of the export arm. It moves an interval by as much."""
    strata = {"firstKeystroke": lambda k: k["duringExport"] and k["position"] == 0, "afterCancellationKey": lambda k: 1 <= k["position"] <= 3,
              "burstStart": lambda k: k["duringExport"] and k["position"] < 10, "sustained": lambda k: k["duringExport"] and k["position"] >= 10}
    for name, rounds in records.items():
        typed = {stratum: [k["handlerMilliseconds"] + added for r in rounds for k in r["exportArm"] if keep(k)] for stratum, keep in strata.items()}
        for x in result[name]["strata"]:
            times = typed[x["name"]]
            assert len(times) == x["export"]["count"]
            if x["difference"]["upper"] + added > 1 or late(times) / len(times) > x["control"]["overBudgetShare"] + .01:
                return False
            if x["name"] == "afterCancellationKey" and p95(times) >= LIMIT:
                return False
        if p95(typed["firstKeystroke"]) >= LIMIT:
            return False
    return True


def e9():
    tool = runpy.run_path(str(EARLIER / "audit-typing.py"))
    for name, title in (("asis", "host left alone"), ("focal", "host held in the role of the app in front")):
        raw = gzip.decompress((HERE / f"typing/{name}.log.gz").read_bytes())
        receipt = json.loads((HERE / f"typing/{name}.json").read_bytes())
        result = tool["audit"](raw)
        assert hashlib.sha256(raw).hexdigest() == receipt["recordsSHA256"] and result == receipt["audit"]
        assert all(all(item["gates"]) for item in result.values()) == (receipt["exitCode"] == 0)
        reports = [json.loads(line[len(tool["PREFIX"]):]) for line in raw.splitlines()]
        records = {f"{r['summary']['scenario']}.{r['summary']['product']}": r["rounds"] for r in reports}
        loads = [r[side] for rounds in records.values() for r in rounds for side in ("loadBefore", "loadAfter")]
        print(f"{name}, {title}. Load {receipt['entryLoad'][0]:.1f} at admission, {min(loads):.1f}-{max(loads):.1f} during the rounds. Times in ms from the start of an insertion to the hosted update")
        for report, rounds in records.items():
            item, (scenario, product) = result[report], report.split(".")
            gates = " ".join(f"G{n} {'PASS' if passed else 'FAIL'}" for n, passed in enumerate(item["gates"]))
            keys = [(k, r) for r in rounds for k in r["exportArm"] if k["duringExport"]]
            control = [k["handlerMilliseconds"] for r in rounds for k in r["withoutExport"]]
            print(f"  {scenario:14} {product:4} {gates}  during the export n {len(keys):3}  longest {max(k['handlerMilliseconds'] for k, _ in keys):6.2f}"
                  f"  >=16 {late([k['handlerMilliseconds'] for k, _ in keys])}  without n {len(control)}  >=16 {late(control)}")
            for x in item["strata"]:
                print(f"      {x['name']:20} n {x['control']['count']:3}/{x['export']['count']:3}  median {x['control']['median']:5.2f} -> {x['export']['median']:5.2f}"
                      f"  difference {x['difference']['estimate']:+.2f} (95% {x['difference']['lower']:+.2f} to {x['difference']['upper']:+.2f})"
                      f"  p95 {x['control']['p95']:5.2f} -> {x['export']['p95']:5.2f}")
            for k, r in keys:
                if k["startDelayMilliseconds"] + k["handlerMilliseconds"] >= LIMIT:
                    print(f"      {k['startDelayMilliseconds'] + k['handlerMilliseconds']:.2f} ms from the deadline in round {r['index']} position {k['position']}:"
                          f" waited {k['startDelayMilliseconds']:.2f} to start and took {k['handlerMilliseconds']:.2f}, {k['handlerCPUMilliseconds']:.2f} of that on the CPU,"
                          f" load {r['loadBefore']:.0f} before the round and {r['loadAfter']:.0f} after it")
        print("  With a constant added to every key of the export arm: "
              + ", ".join(f"{added} ms {'passes' if still_passes(records, result, added) else 'FAILS'}" for added in (0, 1, 2, 3, 4, 5)))


if __name__ == "__main__":
    commands = {"formal": lambda: judge("launches.jsonl.gz", "--check"),
                "exploratory": lambda: judge("exploratory.jsonl.gz", "--by-order"),
                "followup": followup, "archive": archive, "e9": e9}
    if len(sys.argv) != 2 or sys.argv[1] not in commands:
        sys.exit(__doc__)
    commands[sys.argv[1]]()
