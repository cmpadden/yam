# `just run sessions list` and `just run -- sessions list` both forward args.
# Keep Nix's build shell from becoming yam's default pane shell.
run *args: preflight
    args='{{ args }}'; nix develop --command env SHELL="${SHELL:-/bin/sh}" zig build run -- ${args#-- }

# Check this worktree's pinned Ghostty checkout and bundled translate-c. No fetch.
preflight:
    #!/bin/sh
    if ! status=$(git submodule status --recursive -- deps/ghostty) ||
       [ -z "$status" ] || printf '%s\n' "$status" | grep -q '^[+U-]' ||
       [ ! -f deps/ghostty/build.zig ] || [ ! -f deps/ghostty/build.zig.zon ] ||
       [ ! -f deps/ghostty/pkg/translate-c/build.zig ] || [ ! -f deps/ghostty/pkg/translate-c/build.zig.zon ]; then
        echo 'This worktree needs its pinned Ghostty checkout, which includes translate-c.' >&2
        echo 'To initialize or align it, run: git submodule update --init --recursive -- deps/ghostty' >&2
        exit 1
    fi

build: preflight
    nix develop --command zig build

# Format + unit/CLI tests by default; pass existing targets to focus (e.g. just check test-pane-run).
[positional-arguments]
check *targets: preflight
    nix develop --command sh -ec 'zig fmt --check build.zig build.zig.zon src; if [ "$#" -eq 0 ]; then set -- test; fi; exec zig build --summary failures "$@"' check "$@"

test: preflight
    nix develop --command zig build test test-crash

verify seeds="1000" steps="120": preflight
    nix develop --command zig build verify -- --seeds {{ seeds }} --steps {{ steps }}

# Compare the current checkout against a base revision (default: main).
benchmark base="main": preflight
    nix develop --command scripts/benchmark.sh {{ base }}

install: preflight
    revision="$(git rev-parse --short=12 HEAD)"; dirty=""; test -z "$(git status --porcelain --untracked-files=no)" || dirty=".dirty"; nix develop --command zig build -Doptimize=ReleaseFast -Dversion="dev+${revision}${dirty}" --prefix ~/.local
