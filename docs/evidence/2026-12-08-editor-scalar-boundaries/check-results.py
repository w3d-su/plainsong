import csv
import sys
from pathlib import Path


def load(path):
    edits = {}
    totals = [0, 0, 0]
    with path.open() as stream:
        for row in csv.reader(stream, delimiter="\t", quoting=csv.QUOTE_NONE):
            if row[0] == "counts":
                totals = [previous + int(value) for previous, value in zip(totals, row[3:], strict=True)]
            elif row[0] == "edit":
                key = tuple(row[1:5])
                assert key not in edits
                edits[key] = tuple(row[5:])
    assert len(edits) == totals[1]
    return totals, edits


base_totals, baseline = load(Path(sys.argv[1]))
final_totals, final = load(Path(sys.argv[2]))
assert base_totals == [13174, 8818, 6], base_totals
assert final_totals == [13174, 8818, 0], final_totals
assert baseline.keys() == final.keys()
changed = 0
for key, before in baseline.items():
    after = final[key]
    if before == after:
        continue
    assert key[:2] == ("2", "table"), key
    assert before[:3] == after[:3] and before[3:] == ("3", "0") and after[3:] == ("4", "0")
    changed += 1
assert changed == 6, changed
print("13,174 selections, 8,818 edits, six repaired output carets; every replacement matched")
