# `just run sessions list` and `just run -- sessions list` both forward args.
run *args:
    args='{{args}}'; zig build run -- ${args#-- }

build:
    zig build

test:
    zig build test

# Compare the current checkout against a base revision (default: main).
benchmark base="main":
    scripts/benchmark.sh {{base}}

install:
    zig build -Doptimize=ReleaseFast --prefix ~/.local
