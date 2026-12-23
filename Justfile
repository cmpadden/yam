# `just run sessions list` and `just run -- sessions list` both forward args.
# Keep Nix's build shell from becoming yam's default pane shell.
run *args:
    args='{{ args }}'; nix develop --command env SHELL="${SHELL:-/bin/sh}" zig build run -- ${args#-- }

build:
    nix develop --command zig build

test:
    nix develop --command zig build test test-crash

verify seeds="1000" steps="120":
    nix develop --command zig build verify -- --seeds {{ seeds }} --steps {{ steps }}

# Compare the current checkout against a base revision (default: main).
benchmark base="main":
    nix develop --command scripts/benchmark.sh {{ base }}

install:
    revision="$(git rev-parse --short=12 HEAD)"; dirty=""; test -z "$(git status --porcelain --untracked-files=no)" || dirty=".dirty"; nix develop --command zig build -Doptimize=ReleaseFast -Dversion="dev+${revision}${dirty}" --prefix ~/.local
