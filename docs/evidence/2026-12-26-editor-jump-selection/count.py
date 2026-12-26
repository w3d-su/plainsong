#!/usr/bin/env python3
"""count.py <folder with the probe's output>: for each step, in how many launches the jump was kept."""
import glob, os, re, sys

table, notes, late = {}, [], {}
for path in sorted(glob.glob(os.path.join(sys.argv[1], "*.txt"))):
    name = os.path.basename(path)[:-4]
    mode, _, build = name.split("-")
    lines = [line.rstrip("\n").split("|") for line in open(path, encoding="utf-8")]
    if lines[-1][0] != "DONE":
        notes.append(name); continue
    seen, before, replacements = {}, None, 0
    for _, step, selected, what, order, replaced, _, covered, _ in (line for line in lines if line[0] == "STEP"):
        seen[step] = seen.get(step, 0) + 1
        if covered != "0" and step != "start": notes.append(f"{name} covered at {step}")
        if step == "Replace":  # one press, one replacement, and the next match is selected
            kept = int(replaced) == replacements + 1 and what.startswith("match")
        else:                  # 寫 alone is no match of the query, so look for a selection instead of a match
            kept = selected != before and not selected.endswith(",0")
        if set(order) & set("JD"):
            row = table.setdefault((mode, f"{step} ({seen[step]})" if seen[step] > 1 else step), {})
            row.setdefault(build, []).append(kept)
        before, replacements = selected, int(replaced)
    if os.path.exists(path + ".trace"):  # the copy with late-reads.patch
        written = None
        for line in open(path + ".trace", encoding="utf-8"):
            if found := re.search(r"write Optional\((\{.*?\})\)", line): written = found[1]
            elif found := re.search(r"old read .*?, kept (\{.*?\})", line):
                late.setdefault(name, []).append(found[1] == written)
builds = sorted({b for row in table.values() for b in row}, key=["main", "branch", "trace"].index)
print(f"{'jump kept after the step':46}" + "".join(f"{b:>12}" for b in builds))
for (mode, step), row in table.items():
    print(f"{mode + ': ' + step:46}" + "".join(f"{sum(row.get(b, []))} of {len(row.get(b, []))}".rjust(12) for b in builds))
print(f"{'all':46}" + "".join(f"{sum(sum(r.get(b, [])) for r in table.values())} of {sum(len(r.get(b, [])) for r in table.values())}".rjust(12) for b in builds))
print("not counted:", ", ".join(notes) or "nothing")
if late:
    after = {name: sum(reads) for name, reads in late.items() if any(reads)}
    print(f"{len(late)} launches of trace read an old selection {sum(map(len, late.values()))} times,", f"{sum(after.values())} of them after the write ({after})")
