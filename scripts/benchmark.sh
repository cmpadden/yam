#!/usr/bin/env bash
set -euo pipefail

base=${1:-main}
root=$(git rev-parse --show-toplevel)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/yam-benchmark.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

git clone --quiet --recurse-submodules "$root" "$tmp/base"
git -C "$tmp/base" checkout --quiet "$base"

(cd "$tmp/base" && zig build benchmark >/dev/null 2>&1)
zig build benchmark >/dev/null 2>&1

: > "$tmp/before"
: > "$tmp/after"
run_before() { (cd "$tmp/base" && zig build benchmark) >> "$tmp/before" 2>&1; }
run_after() { zig build benchmark >> "$tmp/after" 2>&1; }
run_before; run_after; run_after; run_before
run_before; run_after; run_after; run_before
python3 scripts/compare-benchmarks.py "$tmp/before" "$tmp/after"
