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
assert base_totals == [14182, 9362, 12], base_totals
assert final_totals == [14182, 9362, 0], final_totals
assert baseline.keys() == final.keys()
table_changes = quote_changes = 0
for key, before in baseline.items():
    after = final[key]
    if before == after:
        continue
    assert before[:3] == after[:3], key
    if key[:2] == ("2", "table"):
        assert before[3:] == ("3", "0") and after[3:] == ("4", "0")
        table_changes += 1
    else:
        fixture, command, start, end = key
        assert fixture in {"4", "10", "11"} and command == "quote" and start == end, key
        assert before[3:] == (str(int(start) - 2), "0") and int(before[3]) < int(before[0])
        assert after[3:] == (after[0], "0")
        quote_changes += 1
assert (table_changes, quote_changes) == (6, 6)
print("14,182 selections, 9,362 edits, six table and six quote carets repaired; every replacement matched")
