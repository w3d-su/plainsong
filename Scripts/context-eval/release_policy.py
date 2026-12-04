"""Compile the release evidence policy and probe threshold and workload boundaries."""

import math


REFERENCE = {
    "typing": (16, "screen", {}),
    "highlight": (50, "visible", {}),
    "preview": (100, "render", {"sizeKB": 100}),
    "open": (300, "firstPaint", {"sizeKB": 500}),
    "memory": (400, "hostRSS", {"sessions": 8, "webViews": 2, "settled": True}),
}
OTHER_SOURCES = {
    "typing": ["handler", "commit"], "highlight": ["fullDocument"],
    "preview": ["endToEnd"], "open": ["readComplete"], "memory": ["helperRSS", "combinedRSS"],
}
SOURCES = {value[1] for value in REFERENCE.values()}.union(*OTHER_SOURCES.values())
FIELDS = {"sizeKB": int, "sessions": int, "webViews": int, "settled": bool,
          "countsReady": bool, "previewShown": bool, "debounceMS": int}


def compile_policy(policy):
    if not isinstance(policy, dict) or policy.keys() != REFERENCE.keys():
        raise ValueError("expected five release gates")
    for rule in policy.values():
        if not isinstance(rule, dict) or rule.keys() != {"limit", "operator", "source", "where"}:
            raise ValueError("invalid release rule")
        limit = rule["limit"]
        if (type(limit) not in (int, float) or not 0 < limit < math.inf
                or rule["operator"] not in ("lt", "le") or rule["source"] not in SOURCES):
            raise ValueError("invalid threshold or measurement source")
        if not isinstance(rule["where"], dict) or any(
                name not in FIELDS or type(value) is not FIELDS[name] for name, value in rule["where"].items()):
            raise ValueError("invalid workload selector")
    return policy


def classify(rule, source, metadata, value):
    if type(value) not in (int, float) or not 0 <= value < math.inf:
        return "open"
    if rule["source"] != source or not isinstance(metadata, dict):
        return "open"
    if any(type(metadata.get(key)) is not type(expected) or metadata[key] != expected
           for key, expected in rule["where"].items()):
        return "open"
    inside = value < rule["limit"] if rule["operator"] == "lt" else value <= rule["limit"]
    return "pass" if inside else "fail"


def probe(policy):
    checks, observations = {}, {}
    for metric, (limit, source, workload) in REFERENCE.items():
        rule = policy[metric]
        threshold = [classify(rule, source, workload, limit + delta) for delta in (-0.01, 0, 0.01)]
        valid = [workload, {**workload, "countsReady": False, "previewShown": True, "debounceMS": 150},
                 {**workload, "countsReady": True, "previewShown": False, "debounceMS": 0}]
        invalid = [(other, workload) for other in OTHER_SOURCES[metric]]
        for field, value in workload.items():
            invalid.append((source, {**workload, field: not value if isinstance(value, bool) else value + 1}))
            invalid.append((source, {key: val for key, val in workload.items() if key != field}))
        eligible = [classify(rule, source, sample, 0) for sample in valid]
        excluded = [classify(rule, other, sample, 0) for other, sample in invalid]
        checks[metric] = [int(threshold == ["pass", "fail", "fail"]),
                          int(set(eligible) == {"pass"} and set(excluded) == {"open"})]
        observations[metric] = {"boundary": threshold, "eligible": eligible, "nearMiss": excluded}
    return checks, observations


def controls():
    policies = [{name: {"limit": limit, "operator": op, "source": source,
                        "where": workload if op == "lt" else {}}
                 for name, (limit, source, workload) in REFERENCE.items()} for op in ("lt", "le")]
    totals = [sum(sum(points) for points in probe(compile_policy(policy))[0].values()) for policy in policies]
    if totals[0] != 10 or totals[1] > 6:
        raise ValueError(f"control scores {totals}")
    return totals
