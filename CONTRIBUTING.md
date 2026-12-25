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

`just test` runs the unit and crash suites. See the [architecture overview](ARCHITECTURE.md)
and read `.agents/principles.md` before changing production code.

### Deterministic simulations

`just verify` runs the same 1,000 seeds and 120 steps per seed as Linux CI.
The verifier drives window and pane changes, simulated crashes and recovery,
retry receipts, and transport fragmentation. It checks that replay recovers
committed mux state and that pane layouts partition their bounds. These
simulations complement the live PTY and crash tests rather than replacing them.

On failure, rerun the reported seed with the same step count in the Nix shell
(for example, to replay seed 42):

```sh
zig build verify -- --seed 42 --steps 120
```

## Release fallback: build macOS locally

The [release workflow](.github/workflows/release.yml) is the default. If GitHub
Actions cannot acquire an Apple Silicon runner but the Linux job passed, a
maintainer can build the macOS archive on an Apple Silicon Mac. This is a manual
fallback for runner availability, not a way to bypass a failing test.

1. In a separate, clean checkout of the exact pushed release tag, initialize
   submodules with `git submodule update --init --recursive`. Check that
   `uname -sm` reports `Darwin arm64` and that the tag matches `build.zig.zon`.
2. Use the tagged checkout's Nix shell to run formatting, unit, and crash tests
   as above. Follow the tagged release workflow's **Package native archive**
   and **Smoke test archive binary** steps in that shell, with `TAG` set to the
   release tag and the matrix platform set to `macos-arm64`. Check that
   `lipo -archs` reports `arm64` for the executable extracted from
   `yam-${TAG}-macos-arm64.tar.gz`.
3. Confirm that the original release run has finished without publishing, that
   its commit matches the tag, and that the Linux job passed. Download the
   Linux archive and release notes from that exact run:

   ```sh
   gh run download "$RUN_ID" -n yam-linux-x86_64 -n release-metadata -D dist
   ```

4. Follow the workflow's **Create GitHub release** step with `--verify-tag`
   and both archives. Use the downloaded changelog notes and record that the
   macOS archive was built and smoke-tested locally from the same tag as the
   Linux CI archive. Verify that the published release contains both assets.
