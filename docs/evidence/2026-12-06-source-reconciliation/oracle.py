import csv
from functools import lru_cache
from pathlib import Path


@lru_cache(maxsize=None)
def optimal(base, target):
    if not base or not target:
        return {()}
    paths = optimal(base[:-1], target) | optimal(base, target[:-1])
    if base[-1] == target[-1]:
        paths |= {path + ((len(base) - 1, len(target) - 1),) for path in optimal(base[:-1], target[:-1])}
    count = max(map(len, paths))
    return {path for path in paths if len(path) == count}


def main():
    examined = 0
    for base, target, result in csv.reader(Path("candidate-audit.tsv").open(), delimiter="\t"):
        expected = target + "!" if len(optimal(base, target)) == 1 else "~"
        assert result == expected, (base, target, result, expected)
        examined += 1
    print(f"{examined} cases match exhaustive alignment enumeration")


if __name__ == "__main__":
    main()
