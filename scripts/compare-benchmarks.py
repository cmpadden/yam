#!/usr/bin/env python3
"""Combine repeated Yam benchmark reports into a before/after table."""

from __future__ import annotations

import argparse
import statistics
from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class Result:
    ns: tuple[float, ...]
    ops: tuple[float, ...]

    @property
    def median_ns(self) -> float:
        return statistics.median(self.ns)

    @property
    def median_ops(self) -> float:
        return statistics.median(self.ops)

    @property
    def interval(self) -> tuple[float, float]:
        return min(self.ns), max(self.ns)


def parse(path: Path) -> tuple[str, dict[str, Result]]:
    context = ""
    samples: dict[str, tuple[list[float], list[float]]] = {}
    for raw_line in path.read_text().splitlines():
        line = raw_line.strip()
        if line.startswith("ReleaseFast"):
            context = line
        if not line.startswith("|"):
            continue
        columns = [column.strip() for column in line.strip("|").split("|")]
        if len(columns) != 3 or columns[0] in {"Benchmark", "---"}:
            continue
        try:
            ns = float(columns[1])
            ops = float(columns[2])
        except ValueError:
            continue
        ns_samples, ops_samples = samples.setdefault(columns[0], ([], []))
        ns_samples.append(ns)
        ops_samples.append(ops)
    if not samples:
        raise ValueError(f"no benchmark rows found in {path}")
    return context, {
        name: Result(tuple(ns), tuple(ops))
        for name, (ns, ops) in samples.items()
    }


def number(value: float) -> str:
    return f"{value:.1f}"


def measurement(result: Result) -> str:
    low, high = result.interval
    return f"{number(result.median_ns)} [{number(low)}, {number(high)}]"


def assessment(before: Result, after: Result) -> str:
    before_low, before_high = before.interval
    after_low, after_high = after.interval
    if after_high < before_low:
        return "faster in all samples"
    if after_low > before_high:
        return "slower in all samples"
    return "ranges overlap"


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    args = parser.parse_args()

    _, before = parse(args.before)
    context, after = parse(args.after)
    names = list(after)
    names.extend(name for name in before if name not in after)
    sample_counts = sorted({len(result.ns) for result in (*before.values(), *after.values())})
    count_text = "/".join(str(count) for count in sample_counts)

    print("## Yam performance benchmarks: before and after")
    print()
    if context:
        print(context)
        print()
    print(
        f"Lower ns/op is better. Values are median [min, max] from {count_text} "
        "measured runs per revision after an unmeasured warm-up. Revisions use "
        "a balanced ABBA order on the same CI runner."
    )
    print()
    print("| Benchmark | Before ns/op | After ns/op | Change | Assessment | After ops/s |")
    print("| --- | ---: | ---: | ---: | --- | ---: |")
    for name in names:
        old = before.get(name)
        new = after.get(name)
        if old is None:
            print(f"| {name} | new | {measurement(new)} | — | new benchmark | {new.median_ops:.0f} |")
        elif new is None:
            print(f"| {name} | {measurement(old)} | removed | — | removed benchmark | — |")
        else:
            change = ((new.median_ns - old.median_ns) / old.median_ns) * 100 if old.median_ns else 0.0
            print(
                f"| {name} | {measurement(old)} | {measurement(new)} | "
                f"{change:+.1f}% | {assessment(old, new)} | {new.median_ops:.0f} |"
            )


if __name__ == "__main__":
    main()
