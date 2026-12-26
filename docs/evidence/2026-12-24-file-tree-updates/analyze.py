#!/usr/bin/env python3
"""analyze.py <folder with the driver's output>

Time until each typed character is drawn, from the moment the key is posted to the end of the main thread pass that
draws it. The driver cannot see drawing, so that pass is inferred from two counts:

- Instructions. A plain key takes about 46 M, layout and drawing included, and the first key after a pause about 70 M.
  A pass of less than 40 M has not drawn.
- The main thread's CPU time. Instructions are counted for the whole process, so while a folder is being read a short
  pass can show 70 M that other threads executed. The main thread executes at most about 8 M per ms, so a pass that
  handles and draws a first key takes at least 8.75 ms, and any other pass that draws at least 5 ms.

The first pass that meets both, from the one that handles the key on, is the one that draws. Highlighting starts 15 ms
or more after it and is not included. The display's own latency is not included either.

"Longest pass in a pause" is the longest time the main thread was busy at once, from 150 ms after the last key of a
burst until the next key. That is how long a key could have had to wait there. "End of a folder read" is the longest
pass that starts 1.2 s or more after the last key.

Only complete pairs of neighbouring launches are counted. Every other launch, and every number missing before the last
file of a workload, is named first, and the status is then 1. Launches missing after the last file, or a workload
without any file, cannot be seen here: compare the headings and their counts with what was run, four launches per round.
"""
import glob, os, re, statistics, sys

DRAWN = 40  # M instructions
FIRST, OTHER = 8.75, 5.0  # ms of main thread CPU time
BURSTS = ("sweep", "aimed", "folder")
BUILDS = ("before", "after")


def read(path):
    """The timed keys, the main thread's CPU time in passes that start more than 150 ms after the last key, and the
    longest of those passes after each burst, and the pass at the end of each folder read that ended before the next key."""
    keys, previous, position, idle, longest, ends = [], "commit", 0, 0.0, [], []
    for line in open(path, encoding="utf-8"):
        field = line.rstrip("\n").split("|")
        if field[0] == "KEY":
            kind = field[1]
            composing = kind.startswith("mark") and previous.startswith("mark")
            position = position + 1 if kind == "steady" or composing else 1
            if kind == "first":
                longest.append(0.0)
                ends.append(0.0)
            waiting = float(field[6]) < DRAWN or float(field[5]) < (FIRST if kind == "first" else OTHER)
            keys.append(dict(kind=kind, position=position, saved=field[9] == "1", waiting=waiting, later=waiting,
                             drawn=float(field[3]) + float(field[4]),
                             work=float(field[6]), cpu=float(field[5]), cycles=float(field[7])))
            previous = kind
        elif field[0] == "BUSY" and keys:
            key, start, wall, cpu, work, cycles = keys[-1], *map(float, (field[1], *field[3:7]))
            if start > 150:
                idle += cpu
                if longest:
                    longest[-1] = max(longest[-1], wall)
            if key["waiting"]:
                key.update(gap=max(key.get("gap", 0), start - key["drawn"]), drawn=start + wall,
                           work=key["work"] + work, cpu=key["cpu"] + cpu, cycles=key["cycles"] + cycles)
                key["waiting"] = work < DRAWN or cpu < OTHER
            if start >= 1200 and ends:
                ends[-1] = max(ends[-1], wall)
    return [key for key in keys if "warm" not in key["kind"]], idle, longest, [end for end in ends if end > 8]


def group(workload, key):
    if workload == "steady":
        return "Every key"
    if key["position"] == 1:
        return "First key after an autosave" if key["saved"] else "First key, no autosave"
    return {2: "Second key", 3: "Third key"}.get(key["position"], "Fourth to sixth key")


def bursts(keys):
    """The drawing times of all keys of each burst, added up."""
    totals = []
    for key in keys:
        if key["position"] == 1:
            totals.append(0.0)
        totals[-1] += key["drawn"]
    return totals


def spread(values):
    ordered = sorted(values)
    return f"{statistics.median(ordered):.1f} / {ordered[min(len(ordered) - 1, int(len(ordered) * 0.95))]:.1f} / {ordered[-1]:.1f}"


def complete_pairs(launches):
    """The launches of one workload whose pair is complete, one pair after the other.

    The order is before after after before, repeated, so the last launch of a pair and the first of the next are the same
    build, and neighbours of different builds are a pair. There is one exception: a run that stops without a file for its
    next launch leaves that number to the next run, which starts with before. An after and a before are therefore no pair
    if a before comes ahead of them or an after behind them. One case is left: a run stops after the third launch of a
    round, and the next run after its first, again without a file for the launch after it. The names are then those of a
    run that never stopped, and the two are still taken for a pair."""
    builds = {l["launch"]: l["build"] for l in launches}
    runs = []
    for one, two in zip(launches, launches[1:]):
        number, order = one["launch"], (one["build"], two["build"])
        planned = order == ("before", "after") or (
            order == ("after", "before") and builds.get(number - 1) != "before" and builds.get(number + 2) != "after")
        if planned and two["launch"] == number + 1 and one["done"] and two["done"]:
            runs += [one, two]
    return runs


def compare(runs, values, middle=statistics.median, slow=True):
    """One table row: both builds, then one against the other in each pair of neighbouring launches."""
    names = BUILDS
    drawn = {b: [v for l in runs if l["build"] == b for v in values(l["keys"])] for b in names}
    pairs = [sorted(p, key=lambda l: names.index(l["build"])) for p in zip(runs[::2], runs[1::2])]
    change = [middle(values(b["keys"])) - middle(values(a["keys"])) for a, b in pairs]
    counts = " | ".join(f"{sum(d >= 16 for d in drawn[b])} / {sum(d >= 33.3 for d in drawn[b])} of {len(drawn[b])}" for b in names)
    return (f"{spread(drawn[names[0]])} | {spread(drawn[names[1]])} | {statistics.median(change):+.1f} "
            f"({min(change):+.1f} to {max(change):+.1f}) | {sum(c > 0 for c in change)} of {len(change)}" + (f" | {counts}" if slow else ""))


def main():
    launches = []
    for path in glob.glob(os.path.join(sys.argv[1], "*.txt")):
        name = os.path.basename(path)
        workload, launch, build = re.fullmatch(r"(\w+)-(\d+)-(before|after)\.txt", name).groups()
        text = open(path, encoding="utf-8").read()
        launches.append(dict(name=name, workload=workload, launch=int(launch), build=build, done="\nDONE" in text))
        if launches[-1]["done"]:
            keys, idle, longest, ends = read(path)
            launches[-1].update(keys=keys, idle=idle, longest=longest, ends=ends, load=float(re.search(r"\|load ([\d.]+)\|", text)[1]))
    if not launches:
        sys.exit(f"no launches in {sys.argv[1]}")
    launches.sort(key=lambda l: (l["workload"], l["launch"], l["build"]))
    paired, missing = {}, {}
    for workload in dict.fromkeys(l["workload"] for l in launches):
        started = [l for l in launches if l["workload"] == workload]
        numbers = {l["launch"] for l in started}
        paired[workload] = complete_pairs(started)
        missing[workload] = [f"no file: {workload}-{n}" for n in range(1, max(numbers)) if n not in numbers] + [
            ("no finished partner: " if l["done"] else "not finished: ") + l["name"] for l in started if l not in paired[workload]]
        for line in missing[workload]:
            print(line)
    print("Drawn, ms: median / p95 / max; change per pair: median (range); slow keys: 16 ms or more / 33.3 ms or more")
    for workload, runs in paired.items():
        if not runs:
            print(f"\n{workload}: no complete pair")
            continue
        print(f"\n{workload}: {len(runs)} launches, load {min(l['load'] for l in runs)}-{max(l['load'] for l in runs)}"
              + (f", INCOMPLETE: {len(missing[workload])} missing or left out" if missing[workload] else ""))
        names = list(dict.fromkeys(group(workload, k) for l in runs for k in l["keys"]))
        for name in names:
            print(f"| {name} | {compare(runs, lambda keys: [k['drawn'] for k in keys if group(workload, k) == name])} |")
        if workload in BURSTS:
            print(f"| Second and third key together | {compare(runs, lambda keys: [k['drawn'] for k in keys if k['position'] in (2, 3)])} |")
            print(f"| All keys of a burst, added up | {compare(runs, bursts, slow=False)} |")
            print("  Longest pass in a pause, ms: " + "; ".join(
                f"{b} {spread([v for l in runs if l['build'] == b for v in l['longest']])}, "
                f"{sum(v >= 16 for l in runs if l['build'] == b for v in l['longest'])} of "
                f"{sum(len(l['longest']) for l in runs if l['build'] == b)} at least 16 ms" for b in BUILDS))
            print("  End of a folder read, ms: " + "; ".join(
                f"{b} {spread([v for l in runs if l['build'] == b for v in l['ends']])} of {sum(len(l['ends']) for l in runs if l['build'] == b)}"
                for b in BUILDS))
        print(f"| All keys, change of the mean | {compare(runs, lambda keys: [k['drawn'] for k in keys], statistics.mean)} |")
        for name in names:
            print(f"  {name}: " + "; ".join(
                f"{b} {statistics.median(k['work'] for k in keys):.1f} M instructions, {statistics.median(k['cpu'] for k in keys):.1f} ms CPU, "
                f"{statistics.median(k['cycles'] / k['cpu'] for k in keys):.2f} M cycles per ms"
                for b in BUILDS for keys in [[k for l in runs if l["build"] == b for k in l["keys"] if group(workload, k) == name]] if keys))
        print("  Mean of all keys, ms: " + "; ".join(
            f"{b} {statistics.mean(k['drawn'] for l in runs if l['build'] == b for k in l['keys']):.1f}" for b in BUILDS))
        print("  Main thread CPU between bursts, ms per launch: " + "; ".join(
            f"{b} {statistics.median(l['idle'] for l in runs if l['build'] == b):.0f}" for b in BUILDS))
    keys = [key for runs in paired.values() for l in runs for key in l["keys"]]
    later = [key for key in keys if key["later"]]
    if keys:
        print(f"\nKeys drawn in a pass after their own: {len(later)} of {len(keys)}, {sum(key['waiting'] for key in later)} of them not found. "
              f"Longest gap before a pass on the way: {max((key['gap'] for key in later), default=0):.1f} ms.")
    count = sum(map(len, missing.values()))
    if count:
        # The tables still hold for the pairs in them, but not for the whole measurement. The reasons at the top have
        # scrolled away by now, and a script that calls this one sees only the status.
        sys.stdout.flush()
        sys.exit(f"INCOMPLETE. Launches missing or left out of every number above: {count}")


main()
