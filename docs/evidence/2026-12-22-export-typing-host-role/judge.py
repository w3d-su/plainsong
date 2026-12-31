"""Judge role-controlled launches by the checks fixed in plan.txt.
usage: judge.py <folder with launches.jsonl> [--check] [--by-order]
--check exits 1 when a primary check fails. Adjacent launches form a pair unless --by-order is given."""
import json, math, random, sys
from pathlib import Path
from statistics import median
import analyze

SEED, DRAWS, LIMIT = 396, 10_000, 16.0
p95 = lambda v: sorted(v)[math.ceil(len(v) * .95) - 1]
late = lambda v: sum(x >= LIMIT for x in v)


def load(folder):
    launches, rejected = [], []
    for line in (Path(folder) / "launches.jsonl").open():
        r = json.loads(line)
        wanted = "1" if r["role"] == "focal" else "4"
        if r["error"] or r["code"] != 0 or not r["roles"] or not r["roles"][-1].endswith("final " + wanted):
            rejected.append((r["n"], r["arm"], r["role"], r["error"] or r["roles"][-1:])); continue
        _, _, keys, ops = analyze.parse(r["rows"], r["arm"], False)
        pdf = [k for k in keys if k["label"] == "pdf"]
        assert [k["deadline"] for k in pdf[:32]] == [40 + 80 * i for i in range(32)]
        launches.append(dict(n=r["n"], arm=r["arm"], role=r["role"], load=r["load"], pdf=pdf, finish=ops["pdf-keys"]["finish"],
                             html=[k for k in keys if k["label"] == "html"],
                             idle=[k for k in keys if k["label"] == "idle" and k["index"] >= 2]))
    by_number = {l["n"]: l for l in launches}
    pairs = {}
    if "--by-order" in sys.argv:  # the exploratory role run was not laid out in adjacent pairs
        for role in ("focal", "asis"):
            a, b = ([l for l in launches if (l["arm"], l["role"]) == (arm, role)] for arm in ("main", "pdf"))
            pairs[role] = list(zip(a, b))
        return launches, rejected, pairs
    for n in sorted(by_number):
        if n % 2 and n + 1 in by_number:
            a, b = sorted((by_number[n], by_number[n + 1]), key=lambda l: l["arm"])
            assert (a["arm"], b["arm"], a["role"]) == ("main", "pdf", b["role"]), n
            pairs.setdefault(a["role"], []).append((a, b))
    return launches, rejected, pairs


def interval(rows, statistic):
    rng = random.Random(SEED); draws = []
    for _ in range(DRAWS):
        sample = rng.choices(rows, k=len(rows))
        a, b = [x for r in sample for x in r[0]], [x for r in sample for x in r[1]]
        if a and b: draws.append(statistic(b) - statistic(a))
    draws.sort()
    return draws[int(.025 * len(draws))], draws[int(.975 * len(draws)) - 1]


def compare(title, rows):
    a, b = [x for r in rows for x in r[0]], [x for r in rows for x in r[1]]
    if not a or not b: print(f"  {title:34} no keys"); return None
    lo, hi = interval(rows, median); plo, phi = interval(rows, p95)
    both = [(median(r[0]), median(r[1])) for r in rows if r[0] and r[1]]
    print(f"  {title:34} n {len(a)}/{len(b)}  p50 {median(a):6.3f} -> {median(b):6.3f} ({median(b)-median(a):+.3f}, 95% {lo:+.3f} to {hi:+.3f})"
          f"  p95 {p95(a):6.3f} -> {p95(b):6.3f} ({plo:+.2f} to {phi:+.2f})  >=16 {late(a)} -> {late(b)}  slower pairs {sum(y > x for x, y in both)}/{len(both)}")
    return hi <= 1.0 and late(b) / len(b) - late(a) / len(a) <= .01


def main():
    launches, rejected, pairs = load(sys.argv[1])
    loads = [l["load"] for l in launches]
    print(f"{len(launches)} launches, load {min(loads):.1f}-{max(loads):.1f}, median {median(loads):.1f}; rejected: {rejected or 'none'}")
    passed = {}
    for role in ("focal", "asis"):
        if role not in pairs: continue
        group = pairs[role]
        print(f"\nhost role {role}: {len(group)} pairs; short PDF finish median {median(a['finish'] for a, _ in group):.0f} -> {median(b['finish'] for _, b in group):.0f} ms")
        pick = lambda keep: [([k["total"] for k in a["pdf"][:32] if keep(k, a, b)], [k["total"] for k in b["pdf"][:32] if keep(k, a, b)]) for a, b in group]
        fixed = lambda k, a, b: k["index"] >= 2
        done = lambda k, a, b: fixed(k, a, b) and k["deadline"] >= max(a["finish"], b["finish"])
        one = compare("PRIMARY 1: all 30 keys", pick(fixed))
        two = compare("PRIMARY 2: after both finished", pick(done))
        compare("both still exporting", pick(lambda k, a, b: fixed(k, a, b) and k["deadline"] < min(a["finish"], b["finish"])))
        for action in ("return", "backspace"):
            compare("all 30 keys, " + action, pick(lambda k, a, b: fixed(k, a, b) and k["action"] == action))
            compare("after both finished, " + action, pick(lambda k, a, b: done(k, a, b) and k["action"] == action))
        for lo, hi in ((0, 160), (160, 600)):
            own = lambda l: [k["total"] for k in l["pdf"] if lo <= k["deadline"] - l["finish"] < hi]
            compare(f"{lo}-{hi} ms after each own finish", [(own(a), own(b)) for a, b in group])
        near = [[k for pair in group for k in pair[i]["pdf"] if k["action"] == "return" and abs(k["deadline"] - pair[i]["finish"]) <= 40] for i in (0, 1)]
        waits = [[k["handler"] - k["handlerCPU"] for k in v] for v in near]
        print(f"  {'Return within 40 ms of the finish':34} n {len(near[0])}/{len(near[1])}  handler off the CPU, max {max(waits[0], default=0):.2f} -> {max(waits[1], default=0):.2f}, >=4 ms {sum(w >= 4 for w in waits[0])} -> {sum(w >= 4 for w in waits[1])}"
              f"  >=16 {late([k['total'] for k in near[0]])} -> {late([k['total'] for k in near[1]])}, only because of that wait {sum(k['total'] >= LIMIT > k['total'] - w for k, w in zip(near[0], waits[0]))} -> {sum(k['total'] >= LIMIT > k['total'] - w for k, w in zip(near[1], waits[1]))}")
        html = lambda a, b: [[k["total"] for k in l["html"] if 2 <= k["index"] < min(len(a["html"]), len(b["html"]))] for l in (a, b)]
        compare("HTML export, positions in both", [tuple(html(a, b)) for a, b in group])
        compare("ordinary typing, no export", [([k["total"] for k in a["idle"]], [k["total"] for k in b["idle"]]) for a, b in group])
        first = [[k["total"] for pair in group for k in pair[i]["pdf"][:2]] for i in (0, 1)]
        three = p95(first[1]) < LIMIT
        print(f"  {'PRIMARY 3: first two keys':34} n {len(first[0])}/{len(first[1])}  p50 {median(first[0]):.3f} -> {median(first[1]):.3f}  p95 {p95(first[0]):.3f} -> {p95(first[1]):.3f}  >=16 {late(first[0])} -> {late(first[1])}")
        passed[role] = [one, two, three]
        print("  checks 1/2/3:", " ".join("PASS" if x else "FAIL" for x in passed[role]), "" if role == "focal" else "(not a gate)")
    if "--check" in sys.argv and not all(passed.get("focal", [False])): sys.exit(1)


main()
