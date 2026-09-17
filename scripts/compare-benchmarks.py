#!/usr/bin/env python3
"""Combine two Yam Markdown benchmark reports into a before/after table."""

from __future__ import annotations

import argparse
from pathlib import Path


def parse(path: Path) -> tuple[str, dict[str, tuple[float, float]]]:
    context = ""
    results: dict[str, tuple[float, float]] = {}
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
            results[columns[0]] = (float(columns[1]), float(columns[2]))
        except ValueError:
            continue
    if not results:
        raise ValueError(f"no benchmark rows found in {path}")
    return context, results


def number(value: float) -> str:
    return f"{value:.1f}"


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    args = parser.parse_args()

    _, before = parse(args.before)
    context, after = parse(args.after)
    names = list(after)
    names.extend(name for name in before if name not in after)

    print("## Yam performance benchmarks: before and after")
    print()
    if context:
        print(context)
        print()
    print("Lower ns/op is better. Both revisions run sequentially on the same CI runner.")
    print()
    print("| Benchmark | Before ns/op | After ns/op | Change | After ops/s |")
    print("| --- | ---: | ---: | ---: | ---: |")
    for name in names:
        old = before.get(name)
        new = after.get(name)
        if old is None:
            print(f"| {name} | new | {number(new[0])} | — | {new[1]:.0f} |")
        elif new is None:
            print(f"| {name} | {number(old[0])} | removed | — | — |")
        else:
            change = ((new[0] - old[0]) / old[0]) * 100 if old[0] else 0.0
            print(
                f"| {name} | {number(old[0])} | {number(new[0])} | "
                f"{change:+.1f}% | {new[1]:.0f} |"
            )


if __name__ == "__main__":
    main()
