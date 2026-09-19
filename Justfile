# `just run sessions list` and `just run -- sessions list` both forward args.
run *args:
    args='{{args}}'; zig build run -- ${args#-- }

build:
    zig build

test:
    zig build test
    zig build benchmark

install:
    zig build -Doptimize=ReleaseFast --prefix ~/.local
