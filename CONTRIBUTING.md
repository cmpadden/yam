# Contributing to yam

## Build from source

yam uses Zig **0.17.0+**. The repository's `flake.nix` pins Zig **0.17.1** and
provides `just`. CI uses the same development shell.

```sh
git clone --recurse-submodules https://github.com/cmpadden/yam.git
cd yam
nix develop
zig build
./zig-out/bin/yam
```

For an existing checkout, run `git submodule update --init --recursive` before
building. `just run` builds and runs the checkout, and `just install` installs
it under `~/.local`.

## Verify changes

In the Nix shell:

```sh
zig fmt --check build.zig build.zig.zon src
zig build test
zig build test-crash          # Python 3; isolated SIGKILL recovery tests
zig build verify -- --seeds 1000 --steps 120
```

`just test` runs the unit and crash suites; `just verify` runs the deterministic
simulation.

See the [architecture overview](ARCHITECTURE.md) and read
`.agents/principles.md` in your checkout before changing production code.
