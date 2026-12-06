import base64
from itertools import product
from random import Random
from struct import unpack


def units(value):
    raw = value.encode("utf-16-le")
    return unpack(f"<{len(raw) // 2}H", raw)


def unique(left, right):
    right = units(right)
    previous = [(0, 1)] * (len(right) + 1)
    for old in units(left):
        row = [(0, 1)]
        for column, new in enumerate(right, 1):
            diagonal, top, side = previous[column - 1], previous[column], row[-1]
            match = diagonal[0] + 1 if old == new else -1
            length = max(top[0], side[0], match)
            count = (top[1] if top[0] == length else 0) + (side[1] if side[0] == length else 0)
            if diagonal[0] == length:
                count -= diagonal[1]
            if match == length:
                count += diagonal[1]
            row.append((length, count))
        previous = row
    return previous[-1][1] == 1


def record(left, right):
    words = [left + "#", left + "!", right + "#", right + "!" if unique(left, right) else None]
    print("\t".join("~" if word is None else base64.b64encode(word.encode()).decode() for word in words))


def main():
    words = ["".join(chars) for size in range(5) for chars in product("abc", repeat=size)]
    for left, right in product(words, repeat=2):
        record(left, right)
    random = Random(35106)
    alphabet = ["a", "b", "c", "d", "e", "\r", "\n", "🙂", "🙃", "é", "e\u0301"]
    for _ in range(12000):
        prefix = "".join(random.choices(alphabet, k=random.randrange(15)))
        suffix = "".join(random.choices(alphabet, k=random.randrange(15)))
        left, right = ("".join(random.choices(alphabet, k=random.randrange(24))) for _ in range(2))
        record(prefix + left + suffix, prefix + right + suffix)


if __name__ == "__main__":
    main()
