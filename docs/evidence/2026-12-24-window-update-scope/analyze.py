#!/usr/bin/env python3
"""analyze.py <folder with the driver's output>

Time until each typed character is drawn, from the moment the key is posted to the end of the main thread pass that
draws it. The driver cannot see drawing, so that pass is inferred. It is the pass that handles the key, if that one
executes at least 40 M instructions: a plain key takes about 47 M, layout and drawing included. Otherwise it is the
next pass, and the last line of the output shows that this one is always large enough. Highlighting starts 20 ms or
more after the pass that handles the key and is not included, except in the search workload on main, where it can
fall into the key's own long pass. The display's own latency is not included either.

On main another long pass often follows a key's own long pass at once. It does not count, which favours main.
"""
import glob, os, re, statistics, sys

DRAWN = 40  # M instructions
BURSTS = ("file", "folder", "search", "large", "control")


def builds(workload):
    return ("main", "postponed") if workload == "control" else ("main", "branch")


def read(path):
    """The timed keys, and the main thread's CPU time in passes that start more than 150 ms after the last key."""
    keys, previous, position, idle = [], "commit", 0, 0.0
    for line in open(path, encoding="utf-8"):
        field = line.rstrip("\n").split("|")
        if field[0] == "KEY":
            kind = field[1]
            composing = kind.startswith("mark") and previous.startswith("mark")
            position = position + 1 if kind == "steady" or composing else 1
            keys.append(dict(kind=kind, position=position, saved=field[9] == "1", waiting=True,
                             drawn=float(field[3]) + float(field[4]), own=float(field[6]),
                             work=float(field[6]), cpu=float(field[5]), cycles=float(field[7])))
            previous = kind
        elif field[0] == "BUSY" and keys:
            key, start, wall, cpu, work, cycles = keys[-1], *map(float, (field[1], *field[3:7]))
            idle += cpu if start > 150 else 0
            if key["waiting"] and key["own"] < DRAWN:
                key.update(next=(work, start - key["drawn"]), drawn=start + wall,
                           work=key["work"] + work, cpu=key["cpu"] + cpu, cycles=key["cycles"] + cycles)
            key["waiting"] = False
    return [key for key in keys if "warm" not in key["kind"]], idle


def group(workload, key):
    if key["kind"].startswith("mark"):
        if key["position"] == 1:
            return "First key of a phrase"
        if key["position"] > 3:
            return "Later composing keys"
        if key["kind"] == "mark-afterpause":
            return "Second and third key, phrase after a pause"
        return f"{'Second' if key['position'] == 2 else 'Third'} key, phrase right after a commit"
    if key["kind"].startswith("commit"):
        return "Commit after an autosave" if key["saved"] else "Commit"
    if workload == "steady":
        return "Every key"
    if key["position"] == 1:
        return "First key after a pause" if workload == "control" else "First key after an autosave" if key["saved"] \
            else "First key, no autosave"
    return "Second and third key" if key["position"] <= 3 else "Fourth to sixth key"


def bursts(keys):
    """The drawing times of all keys of each burst, added up."""
    totals = []
    for key in keys:
        if key["position"] == 1:
            totals.append(0.0)
        totals[-1] += key["drawn"]
    return totals


def phrases(keys, kind):
    """The drawing times of all keys of each phrase, its commit included, added up."""
    totals, composing = [], None
    for key in keys:
        if key["position"] == 1 and key["kind"].startswith("mark"):
            composing = key["kind"]
            if composing == kind:
                totals.append(0.0)
        if composing == kind:
            totals[-1] += key["drawn"]
    return totals


def spread(values):
    ordered = sorted(values)
    return f"{statistics.median(ordered):.1f} / {ordered[min(len(ordered) - 1, int(len(ordered) * 0.95))]:.1f} / {ordered[-1]:.1f}"


def compare(runs, values, middle=statistics.median, slow=True):
    """One table row: both builds, then one against the other in each pair of neighbouring launches."""
    names = builds(runs[0]["workload"])
    drawn = {b: [v for l in runs if l["build"] == b for v in values(l["keys"])] for b in names}
    pairs = [sorted(p, key=lambda l: names.index(l["build"])) for p in zip(runs[::2], runs[1::2])]
    change = [middle(values(b["keys"])) - middle(values(a["keys"])) for a, b in pairs]
    counts = " | ".join(f"{sum(d >= 16 for d in drawn[b])} / {sum(d >= 33.3 for d in drawn[b])} of {len(drawn[b])}" for b in names)
    return (f"{spread(drawn[names[0]])} | {spread(drawn[names[1]])} | {statistics.median(change):+.1f} "
            f"({min(change):+.1f} to {max(change):+.1f}) | {sum(c > 0 for c in change)} of {len(change)}" + (f" | {counts}" if slow else ""))


def main():
    launches = []
    for path in glob.glob(os.path.join(sys.argv[1], "*.txt")):
        workload, launch, build = re.fullmatch(r"(\w+)-(\d+)-(main|branch|postponed)\.txt", os.path.basename(path)).groups()
        text = open(path, encoding="utf-8").read()
        if "\nDONE" not in text:
            print("not finished:", os.path.basename(path))
            continue
        keys, idle = read(path)
        launches.append(dict(workload=workload, launch=int(launch), build=build, keys=keys, idle=idle,
                             load=float(re.search(r"\|load ([\d.]+)\|", text)[1])))
    launches.sort(key=lambda l: (l["workload"], l["launch"]))
    print("Drawn, ms: median / p95 / max; change per pair: median (range); slow keys: 16 ms or more / 33.3 ms or more")
    for workload in dict.fromkeys(l["workload"] for l in launches):
        runs = [l for l in launches if l["workload"] == workload]
        runs = runs[:len(runs) // 2 * 2]
        print(f"\n{workload}: {len(runs)} launches, load {min(l['load'] for l in runs)}-{max(l['load'] for l in runs)}")
        names = list(dict.fromkeys(group(workload, k) for l in runs for k in l["keys"]))
        for name in names:
            print(f"| {name} | {compare(runs, lambda keys: [k['drawn'] for k in keys if group(workload, k) == name])} |")
        if workload == "zhuyin":
            for kind, name in (("mark-afterpause", "Whole phrase after a pause"), ("mark-next", "Whole phrase right after a commit")):
                print(f"| {name}, added up | {compare(runs, lambda keys: phrases(keys, kind), slow=False)} |")
        if workload in BURSTS:
            print(f"| Every key but the first | {compare(runs, lambda keys: [k['drawn'] for k in keys if k['position'] > 1])} |")
            print(f"| Six keys of a burst, added up | {compare(runs, bursts, slow=False)} |")
        print(f"| All keys, change of the mean | {compare(runs, lambda keys: [k['drawn'] for k in keys], statistics.mean)} |")
        for name in names:
            print(f"  {name}: " + "; ".join(
                f"{b} {statistics.median(k['work'] for k in keys):.1f} M instructions, {statistics.median(k['cpu'] for k in keys):.1f} ms CPU, "
                f"{statistics.median(k['cycles'] / k['cpu'] for k in keys):.2f} M cycles per ms"
                for b in builds(workload) for keys in [[k for l in runs if l["build"] == b for k in l["keys"] if group(workload, k) == name]] if keys))
        print("  Mean of all keys, ms: " + "; ".join(
            f"{b} {statistics.mean(k['drawn'] for l in runs if l['build'] == b for k in l['keys']):.1f}" for b in builds(workload)))
        print("  Main thread CPU between bursts, ms per launch: " + "; ".join(
            f"{b} {statistics.median(l['idle'] for l in runs if l['build'] == b):.0f}" for b in builds(workload)))
    later = [key["next"] for l in launches for key in l["keys"] if "next" in key]
    print(f"\nKeys drawn in the pass after their own: {len(later)} of {sum(len(l['keys']) for l in launches)}. That pass executes "
          f"{min(work for work, _ in later):.1f} M instructions or more and starts up to {max(gap for _, gap in later):.1f} ms after the first.")


main()
