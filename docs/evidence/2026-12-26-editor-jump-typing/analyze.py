#!/usr/bin/env python3
"""analyze.py [--pairs] <folder with the driver's output>

--pairs prints only how many pairs count, and no times: it tells whether more launches are needed without showing
what they would be compared with.

Time until each typed character is drawn, from the moment the key is posted to the end of the main thread pass that
draws it. The driver cannot see drawing, so that pass is inferred. The work of a key falls into one pass or into two
that follow each other directly, and both ways execute the same number of instructions in all. So a pass that starts
within 8 ms of the end of the key's own pass counts too. The last line of the output shows that nothing else starts
that early. Highlighting comes later and is not included. Neither is the display's own latency.

"Until the next key" adds up the main thread's CPU time in the key's own pass and in every other pass over 1 ms before
the next key, so it also holds highlighting. It lacks the window update when Find's counter returns if the next key had
to wait for that update, as most did with the bar open.
"""
import glob, os, re, statistics, sys

DIRECTLY = 8  # ms
BUILDS = ("main", "branch")
WORKLOADS = ("closed", "closed175", "plain", "swept", "fast", "open150", "between", "open", "open300", "dense175", "dense200")
# M instructions, of the whole process. While Find published through AppState, a key up to UPDATE updated no window, one
# above it did, and one above CLEAR also cleared Find's counter and highlight. With a query that matches often, a count
# that ran on another thread beside a key also reached CLEAR. Since the counter and the highlight publish on their own, no
# key updates the window, and one above UPDATE either cleared them or had a count beside it, which costs it no time. Only
# WAITED tells which keys met a count that came back.
UPDATE, CLEAR = 85, 250
WAITED = 1  # ms that a key waited for the main thread
# M instructions. Up to that many, a key did nothing for Find and no count ran beside it. Above it are also the keys that
# wrap a line, two or three of a hundred.
ALONE = 49
CLOSED = ("plain", "swept", "closed", "closed175")  # The workloads without an open bar.
# The one-minute load run-typing.sh waits for. A pair with a launch that began at this load or above is left out.
BUSY = 26
# Highlighting and other later work starts this many ms after a key's own pass, with few exceptions.
LATER = 23


def read(path):
    keys = []
    for line in open(path, encoding="utf-8"):
        field = line.rstrip("\n").split("|")
        if field[0] == "KEY":
            keys.append(dict(kind=field[1], waiting=True, wait=float(field[3]), drawn=float(field[3]) + float(field[4]),
                             ended=float(field[3]) + float(field[4]), work=float(field[6]), cycles=float(field[7]), cpu=float(field[5]), total=float(field[5])))
        elif field[0] == "BUSY" and keys:
            key, start, wall, cpu, work, cycles = keys[-1], *map(float, (field[1], *field[3:7]))
            key["total"] += cpu
            gap = start - key["ended"]
            if key["waiting"] and gap < DIRECTLY:
                key.update(next=(work, gap), drawn=start + wall, work=key["work"] + work,
                           cycles=key["cycles"] + cycles, cpu=key["cpu"] + cpu)
            elif "later" not in key:
                key["later"] = gap
            key["waiting"] = False
    # The first five keys warm up, and after the last key there is no next one to stop at.
    return [key for key in keys if key["kind"] == "steady"][:-1]


def spread(values):
    ordered = sorted(values)
    return (f"{statistics.median(ordered):.1f} / {statistics.mean(ordered):.1f} / "
            f"{ordered[min(len(ordered) - 1, int(len(ordered) * 0.95))]:.1f} / {ordered[-1]:.1f}")


def difference(pairs, summary):
    """The change between neighbouring launches: its median, its range and how many pairs it slows down."""
    change = [summary(k["drawn"] for k in branch["keys"]) - summary(k["drawn"] for k in main["keys"]) for main, branch in pairs]
    return f"{statistics.median(change):+.1f} ({min(change):+.1f} to {max(change):+.1f})", f"{sum(c > 0 for c in change)} of {len(change)}"


def together(name, pairs):
    """The change of the mean over all these pairs, in ms and in percent of main, with a 95% interval."""
    if len(pairs) < 8:
        return
    z, df = 1.959964, len(pairs) - 1  # Student's t from the normal quantile, right to 0.001 for this many pairs
    student = (z + (z ** 3 + z) / (4 * df) + (5 * z ** 5 + 16 * z ** 3 + 3 * z) / (96 * df ** 2)
               + (3 * z ** 7 + 19 * z ** 5 + 17 * z ** 3 - 15 * z) / (384 * df ** 3))
    means = [[statistics.mean(k["drawn"] for k in launch["keys"]) for launch in pair] for pair in pairs]
    work = [[statistics.mean(k["work"] for k in launch["keys"]) for launch in pair] for pair in pairs]
    measures = [("time", [b - m for m, b in means], " ms"), ("time", [100 * (b / m - 1) for m, b in means], "%"),
                ("instructions", [100 * (b / m - 1) for m, b in work], "%")]
    # Not where every key of a launch updated the window.
    if all(launch["workload"] in CLOSED and any(k["work"] <= ALONE for k in launch["keys"]) for pair in pairs for launch in pair):
        alone = [[statistics.median(k["work"] for k in launch["keys"] if k["work"] <= ALONE) for launch in pair] for pair in pairs]
        measures.append((f"median of the instructions up to {ALONE} M", [100 * (b / m - 1) for m, b in alone], "%"))
    parts = []
    for what, change, unit in measures:
        middle, margin = statistics.mean(change), student * statistics.stdev(change) / len(change) ** 0.5
        parts.append(f"{what} {middle:+.1f}{unit} ({middle - margin:+.1f} to {middle + margin:+.1f})")
    print(f"{name}, change of the mean with its 95% interval: " + ", ".join(parts)
          + f"; {sum(b > m for m, b in means)} of {len(means)} pairs slower")


def main():
    only_pairs = sys.argv[1] == "--pairs"
    launches = []
    for path in glob.glob(os.path.join(sys.argv[-1], "*.txt")):
        workload, launch, build = re.fullmatch(r"(\w+)-(\d+)-(main|branch)\.txt", os.path.basename(path)).groups()
        text = open(path, encoding="utf-8").read()
        if "\nDONE" not in text:
            print("not finished:", os.path.basename(path))
            continue
        launches.append(dict(workload=workload, launch=int(launch), build=build, keys=read(path),
                             place=re.search(r"\nEND\|caret (\d+)\|", text)[1],
                             load=float(re.search(r"\|load ([\d.]+)\|", text)[1])))
    launches.sort(key=lambda l: (WORKLOADS.index(l["workload"]), l["launch"]))
    if not only_pairs:
        print("Milliseconds until a key is drawn: median / mean / p95 / max\n")
        print("| Workload | main | branch | Change of the mean | Slower pairs | main ≥16 / ≥33.3 | branch ≥16 / ≥33.3 |")
        print("| --- | ---: | ---: | ---: | ---: | ---: | ---: |")
    details, left_out, counted = [], [], {}
    for workload in dict.fromkeys(l["workload"] for l in launches):
        runs = [l for l in launches if l["workload"] == workload]
        pairs = [sorted(pair, key=lambda l: BUILDS.index(l["build"])) for pair in zip(runs[::2], runs[1::2])]
        assert all((main["build"], branch["build"]) == BUILDS for main, branch in pairs), "a launch is missing"
        busy = [pair for pair in pairs if max(l["load"] for l in pair) >= BUSY]
        moved = [pair for pair in pairs if pair[0]["place"] != pair[1]["place"] and pair not in busy]
        pairs = [pair for pair in pairs if pair not in busy and pair not in moved]
        for why, some in (("busy", busy), ("another place", moved)):
            if some:
                left_out.append(f"{workload} " + ", ".join("/".join(str(n) for n in sorted(l["launch"] for l in pair)) for pair in some) + f" ({why})")
        counted[workload] = pairs
        if only_pairs:
            print(f"{workload}: {len(pairs)} pairs count, {len(busy)} busy, {len(moved)} at another place")
        if only_pairs or not pairs:
            continue
        runs = [l for pair in pairs for l in pair]
        keys = {b: [k for l in runs if l["build"] == b for k in l["keys"]] for b in BUILDS}
        drawn = {b: [k["drawn"] for k in keys[b]] for b in BUILDS}
        change, slower = difference(pairs, statistics.mean)
        slow = [f"{sum(d >= 16 for d in drawn[b])} / {sum(d >= 33.3 for d in drawn[b])} of {len(drawn[b])}" for b in BUILDS]
        print(f"| {workload} | {spread(drawn['main'])} | {spread(drawn['branch'])} | {change} | {slower} | {slow[0]} | {slow[1]} |")
        details.append(f"{workload}: {len(runs)} launches, load {min(l['load'] for l in runs)}-{max(l['load'] for l in runs)}; change of the median "
                       + ", slower pairs ".join(difference(pairs, statistics.median)) + "; per key " + "; ".join(
            f"{b} {statistics.median(k['work'] for k in keys[b]):.1f} M instructions, "
            f"{statistics.median(k['cpu'] for k in keys[b]):.1f} ms CPU, {statistics.median(k['total'] for k in keys[b]):.1f} ms CPU until the next key, "
            f"{sum(k['work'] > UPDATE for k in keys[b])} of {len(keys[b])} keys above {UPDATE} M" for b in BUILDS))
        for b in BUILDS:
            groups = {f"up to {UPDATE} M": [k for k in keys[b] if k["work"] <= UPDATE],
                      f"up to {CLEAR} M": [k for k in keys[b] if UPDATE < k["work"] <= CLEAR],
                      f"above {CLEAR} M": [k for k in keys[b] if k["work"] > CLEAR]}
            if workload in ("closed175", "open150", "between", "open", "open300", "dense175", "dense200"):
                details.append(f"{workload}, {b}: " + "; ".join(
                    f"{len(g)} keys {what}, median {statistics.median(k['drawn'] for k in g):.1f} ms and "
                    f"{statistics.median(k['work'] for k in g):.0f} M instructions, {statistics.median(k['wait'] for k in g):.1f} ms of it waiting" for what, g in groups.items() if g))
                waited = [k for k in keys[b] if k["wait"] >= WAITED]
                if waited:
                    details.append(f"{workload}, {b}: {len(waited)} of {len(keys[b])} keys waited {WAITED} ms or more for the main thread, "
                                   f"median {statistics.median(k['drawn'] for k in waited):.1f} ms, {statistics.median(k['wait'] for k in waited):.1f} ms of it waiting")
            alone = [k for k in keys[b] if k["work"] <= ALONE]
            if workload in CLOSED and alone:
                shares = [100 * sum(k["work"] > ALONE for k in l["keys"]) / len(l["keys"]) for l in runs if l["build"] == b]
                details.append(f"{workload}, {b}: {100 - 100 * len(alone) / len(keys[b]):.0f}% of the keys above {ALONE} M ({min(shares):.0f} to {max(shares):.0f}% of a launch); the others "
                               f"median {statistics.median(k['drawn'] for k in alone):.1f} ms, {statistics.median(k['work'] for k in alone):.2f} M instructions, "
                               f"{statistics.median(k['cycles'] for k in alone):.1f} M cycles, {1000 * statistics.median(k['cycles'] / k['cpu'] / 1000 for k in alone):.2f} GHz")
    if only_pairs:
        return
    print("\n" + "\n".join(details))
    print(f"\nPairs left out, because a launch began at a load of {BUSY} or more or the two typed at different places: " + ("; ".join(left_out) or "none") + "\n")
    for group in (("plain", "swept"), ("closed", "closed175"), ("fast", "open150", "between", "open", "open300"), ("dense175", "dense200")):
        group = [workload for workload in group if workload in counted]
        for workload in group:
            together(workload, counted[workload])
        if len(group) > 1:
            together(f"{', '.join(group[:-1])} and {group[-1]} together", [pair for workload in group for pair in counted[workload]])
    keys = [key for l in launches for key in l["keys"]]
    second = [key for key in keys if "next" in key]
    if second:
        print(f"\nKeys drawn in the pass after their own: {len(second)} of {len(keys)}, {sum(k['work'] > UPDATE for k in second)} of them "
              f"above {UPDATE} M. That pass starts up to {max(k['next'][1] for k in second):.1f} ms after the first, and the two execute "
              f"{min(k['work'] for k in second):.1f} M instructions or more. A single pass executes {min(k['work'] for k in keys if 'next' not in k):.1f} M "
              f"or more. Any other pass starts {min(k['later'] for k in keys if 'later' in k):.1f} ms or more after the first, "
              f"{sum(k.get('later', LATER) < LATER for k in keys)} of them before {LATER} ms.")


main()
