run:
    zig build run

build:
    zig build

test:
    zig build test
    zig build benchmark

install:
    zig build -Doptimize=ReleaseFast --prefix ~/.local
