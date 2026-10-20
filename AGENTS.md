# yam agent guidance

Before changing production code, read and follow
[`.agents/principles.md`](.agents/principles.md). It defines yam's
architecture constraints and review gate.

Run builds, formatting, and tests with the project's Zig toolchain inside the
Nix development shell (for example, `nix develop -c zig build test`).
