# yam agent guidance

Before changing production code, read and follow
[`.agents/principles.md`](.agents/principles.md). It defines yam's
architecture constraints and review gate.

Run builds, formatting, and tests with the project's Zig toolchain inside the
Nix development shell. In a fresh worktree, run `just preflight` before building;
if `translate_c` is missing, initialize the pinned Ghostty submodule there.

Use `just check` for formatting and unit tests, or `just check <Zig target>`
for a focused live check. Run full verification after combining changes. Keep
concurrent unit suites in separate checkouts; registry fixtures are checkout-local.

For releases, follow [the manual release workflow](CONTRIBUTING.md#manual-releases):
build macOS locally, dispatch Linux packaging from `main`, and verify both
archives against the release tag before publishing.
