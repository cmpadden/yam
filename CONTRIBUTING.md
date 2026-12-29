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

In a new worktree, `just preflight` checks the pinned Ghostty checkout and
its bundled translate-c without fetching. If the check fails, run
`git submodule update --init --recursive -- deps/ghostty` in that worktree.
`just run` builds and runs the checkout, and `just install` installs it under
`~/.local`.

## Verify changes

```sh
just check                           # formatting and unit/CLI tests
just check test-client-backpressure  # targeted live PTY checks
just test                            # unit and crash recovery suites
just verify                          # seeded deterministic simulations
```

Pass a Zig build target to `just check` to run it instead of the default
`test` target. Keep concurrent unit suites in separate worktrees. See the
[architecture overview](ARCHITECTURE.md) and read `.agents/principles.md`
before changing production code.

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

### Kitty graphics smoke test

`nix develop -c zig build test-graphics` uses a synthetic multipart upload to
exercise the live PTY and daemon path without requiring Kitty. To test a real
`kitten icat` producer, pass an installed `kitten` binary to the same harness:

```sh
nix develop -c zig build
nix develop -c python3 scripts/kitty-graphics.py zig-out/bin/yam /opt/homebrew/bin/kitten
```

The harness starts a local session with a private temporary home and runtime
root. It runs `kitten icat --transfer-mode=stream` inside the pane with a 1×1
PNG and checks for the exact green RGBA pixel under a yam-owned image ID in the
outer PTY. It also checks pane-local query replies, pixel-only resize, detach
cleanup, and reattach. It checks terminal bytes, not GUI rendering or SSH.

### Live input benchmark

```sh
nix develop -c zig build -Doptimize=ReleaseSafe
nix develop -c python3 scripts/benchmark-input.py zig-out/bin/yam
```

The benchmark uses isolated sessions with two visible panes. It reports
key-to-echo p50/p95 from a key written to the client PTY to the completed
rendered response, with the sibling pane idle and while it emits output. A
separate pass measures on-disk journal growth over 10,000 input batches per
scenario. These are local comparisons, not CI thresholds. Allow a few minutes,
or pass `-n 100 --samples 20` for a quick run. Pass multiple executable paths to
compare builds on the same machine.

## Website prototype

The VitePress site in [`site/`](site/) uses Node.js 24 and is independent of the
Zig build. From the repository root:

```sh
npm --prefix site ci
npm --prefix site run dev
npm --prefix site run build
```

Edit [`site/index.md`](site/index.md) for the landing page and
[`docs/usage.md`](docs/usage.md) for the user guide. The static build goes to
`site/.vitepress/dist/`.

### Deploy the website

In the repository's **Settings → Pages**, set **Source** to **GitHub Actions**.
For a repository where Pages is not yet enabled, an admin can also do this with:

```sh
gh api --method POST repos/cmpadden/yam/pages -f build_type=workflow
```

The [Deploy website workflow](.github/workflows/pages.yml) publishes site changes
on `main` to <https://cmpadden.github.io/yam/>. To deploy manually after the
workflow is on `main`:

```sh
gh workflow run pages.yml --repo cmpadden/yam --ref main
```

## Manual releases

Pushing a new tag does not start a release. Build macOS on an Apple Silicon
Mac, not a hosted macOS runner. The optional [release workflow](.github/workflows/release.yml)
only packages Linux and cannot publish. Dispatch it from `main`, **not an old
tag**: older workflow versions may launch a paid macOS runner.

1. Update `build.zig.zon` and `CHANGELOG.md`, commit, and push the matching
   annotated version tag. Set `TAG` to that tag (for example `v0.4.0`).
2. On the Mac, use a clean checkout of that tag with submodules initialized.
   Run `nix develop -c bash scripts/package-release.sh "$TAG"`. For tags that
   predate the script, use its absolute path from a current `main` checkout.
   The script runs formatting, unit and crash tests, builds ReleaseSafe, and
   strips and smoke-tests the archived executable. It writes the archive and
   release notes to `dist/`, alongside a `yam-<tag>-<platform>.unstripped`
   executable for debugging (not for publishing).
3. Repeat on native x86-64 Linux and copy the archive to the Mac, or use the
   Linux-only workflow. Verify that the run used the intended tag and passed:

   ```sh
   gh workflow run release.yml --ref main -f tag="$TAG"
   gh run watch "$RUN_ID" --exit-status
   gh run download "$RUN_ID" -n yam-linux-x86_64 -D dist
   ```

   The workflow keeps the unstripped Linux executable in a separate
   `yam-linux-x86_64-unstripped` artifact.

4. Check both archives and the notes before publishing manually:

   ```sh
   gh release create "$TAG" "dist/yam-$TAG-macos-arm64.tar.gz" \
     "dist/yam-$TAG-linux-x86_64.tar.gz" --verify-tag --title "yam $TAG" \
     --notes-file dist/RELEASE_NOTES.md
   gh release view "$TAG" --json url,assets
   ```
