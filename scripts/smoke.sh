#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
zig build
exec ./zig-out/bin/zmux
