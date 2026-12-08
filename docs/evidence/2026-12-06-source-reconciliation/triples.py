import base64
from functools import lru_cache
from itertools import product
from random import Random
from struct import unpack

from oracle import optimal


def units(text):
    return unpack(f"<{len(text.encode('utf-16-le')) // 2}H", text.encode("utf-16-le"))


@lru_cache(maxsize=16384)
def edits(original, modified):
    alignments = optimal(original, modified)
    if len(alignments) != 1:
        return None
    ranges = []
    start = incoming = 0
    for retained, other in next(iter(alignments)) + ((len(original), len(modified)),):
        if start != retained or incoming != other:
            first, end = start, retained
            replacement = modified[incoming:other]
            if first < len(original) and 0xdc00 <= original[first] <= 0xdfff:
                replacement = original[first - 1:first] + replacement
                first -= 1
            if end < len(original) and 0xdc00 <= original[end] <= 0xdfff:
                replacement += original[end:end + 1]
                end += 1
            ranges.append((first, end, replacement))
        start, incoming = retained + 1, other + 1
    return ranges


def merge(base, current, proposal):
    if base == current:
        return proposal
    if proposal == base or proposal == current:
        return current
    original = units(base)
    first = edits(original, units(current))
    second = edits(original, units(proposal))
    if first is None or second is None:
        return None
    combined = set(first + second)
    for left in first:
        for right in second:
            if left == right:
                continue
            lo, hi, _ = left
            other_lo, other_hi, _ = right
            if (lo == hi == other_lo == other_hi or lo < other_lo < hi or other_lo < lo < other_hi
                    or max(lo, other_lo) < min(hi, other_hi)):
                return None
    for lo, hi, text in sorted(combined, reverse=True):
        original = original[:lo] + text + original[hi:]
    return b"".join(value.to_bytes(2, "little") for value in original).decode("utf-16-le")


def record(base, current, proposal):
    result = merge(base, current, proposal)
    print("\t".join("~" if text is None else base64.b64encode(text.encode()).decode()
                    for text in (base, current, proposal, result)))


def main():
    strings = ["".join(chars) for length in range(5) for chars in product("ab", repeat=length)]
    for base, current, proposal in product(strings, repeat=3):
        record(base, current, proposal)
    rng = Random(19450)
    tokens = ["a", "b", ":", "\0", "\r", "\n", "é", "e\u0301", "🈀", "😀", "😁", "茶"]
    for _ in range(12000):
        base = "".join(rng.choices(tokens, k=rng.randrange(1, 6)))
        branches = []
        for _ in range(2):
            branch = base
            for _ in range(rng.randrange(1, 4)):
                start = rng.randrange(len(branch) + 1)
                end = rng.randrange(start, len(branch) + 1)
                branch = branch[:start] + "".join(rng.choices(tokens, k=rng.randrange(3))) + branch[end:]
            branches.append(branch)
        record(base, *branches)
    optimal.cache_clear()


if __name__ == "__main__":
    main()
