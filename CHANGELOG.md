# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

## [0.5.0] - 2026-12-28

### Added

- Show the focused pane's progress bar in Ghostty when a command reports progress (OSC 9;4). Background panes do not take over the bar, and stale reports expire.
- Send focus events to pane apps that request them (DEC 1004). Palette and default foreground/background changes stay within the pane that requested them; cursor color is not projected.
- Forward native notifications on supported terminals while the attachment is unfocused. Opt in to long-command completion alerts with `command-notify-min-duration-ms`; set `command-notify-failures-only = true` to alert only on a known failure. Completion alerts require shell integration that emits OSC 133 C/D.
- Try experimental Kitty keyboard disambiguation with `YAM_KITTY_KEYS=1` and an updated daemon. Supported apps can distinguish keys such as `Ctrl-I` and `Tab`, while ordinary shells keep legacy input. This is a subset of the Kitty keyboard protocol.

### Changed

- Pause reads from the pane in copy mode until you leave it. A command writing enough output can block until reads resume; other panes continue updating.

### Fixed

- Reject splits that cannot fit without closing the session or saving an invalid layout. Recover on the attaching terminal's actual size and reclaim sockets left by a crash before session metadata was written.
- Restore terminal settings on detach even when output stays blocked. Coalesce resize bursts without interrupting paste, and retry focus reports after pane input drains. Late Kitty keyboard probe replies no longer reach pane apps as keystrokes.
- Keep compatible Kitty images visible during synchronized redraws, and honor explicit palette overrides even when they match the default RGB value.

## [0.4.1] - 2026-12-28

### Changed

- Typing, pasting, and `yam pane send-keys` no longer grow the recovery journal. Input still works in running panes when the journal is full, but saved layout changes remain blocked. An uncertain journal write still blocks input until recovery.
- New sessions show the first pane and shell prompt sooner.
- The sidebar and window picker show colored, right-aligned activity indicators and use a chevron to mark the current or selected window.
- Release archives ship smaller, stripped executables.

### Fixed

- Copy mode no longer follows new output, even after jumping to the bottom. In-place redraws can still change the visible text.
- Closing the focused pane moves focus into the neighboring split that expands, rather than jumping to the lowest pane ID.

## [0.4.0] - 2026-12-27

### Added

- Jump to a pane with `Ctrl-a q`, preview six layouts with `Ctrl-a Space`, and choose from 16 recent paste entries with `Ctrl-a =`. Paste history stays in memory for the life of the session daemon.
- Set `modal-width` and `modal-height` for the pane map, pickers, and session details.
- Get contextual help for command groups such as `yam pane` and `yam window`.

### Changed

- Yanking a selection returns you to the live pane.
- `yam pane send-keys` no longer forces a full redraw or checkpoint. Long-running sessions spend less time maintaining recent journal events.
- New checkpoints record the expected window count so recovery can detect truncation and replay complete journal history when available. Older checkpoints remain readable, but 0.3.0 cannot replay layout-picker changes.

### Fixed

- Full input queues and exhausted session history no longer shut down the daemon. `yam session inspect` reports `journal_full=1` when changes and pane input are blocked.
- Copy mode and bracketed paste no longer follow focus to a different pane. Invalid explicit target IDs no longer select the active pane or window.
- Fixed session discovery races, delayed socket input, and blank panes when resizing during synchronized output.

## [0.3.0] - 2026-12-25

### Added

- Run commands in a visible split without stealing focus. Use `yam whoami --json` to identify the calling pane, `yam pane run` to launch, `yam pane wait` to get the exit status, and `yam pane capture` to read recent terminal text. Install the bundled workflow with `yam skills install <pi|codex|claude>`.
- Zoom the focused pane with `Ctrl-a z`. The sidebar and window picker now show activity reported by pane programs, including when a program needs input.
- Display experimental inline Kitty images, enabled automatically on Kitty and Ghostty when the terminal reports pixel dimensions. Animation and file or shared-memory transfers are not supported.
- Inherit the attached terminal's default foreground and background and follow light/dark changes. Pane-local overrides still take precedence; the ANSI palette is not inherited.
- Install the latest release from the README on Apple Silicon macOS and x86-64 Linux.

### Changed

- **Upgrading from 0.2.0:** The interactive attach protocol changed. Keep the 0.2.0 binary to reconnect to its live sessions. Once an old daemon has stopped, use 0.3.0 to attach to its saved workspace with fresh shells. See the [upgrade guide](docs/usage.md#upgrading-from-020) before replacing your binary.
- Temporary pane labels are reverse-video keycaps. Set `pane-label-position` to center them or move them to a corner.

### Fixed

- Find live sessions after a terminal restart even if `TMPDIR` changes. An explicit `XDG_RUNTIME_DIR` still needs to match across terminals.
- Redraw idle clients on terminal resize. Fix whole-line yanks, copy cursor placement after resize, and slow clipboard transfers. Paste from yam's buffer now follows the focused application's bracketed paste mode.
- Keep pane program activity tied to the root report and clear it when the pane closes.

## [0.2.0] - 2026-12-23

`v0.1.0` was tagged but not published. If you're upgrading from `v0.0.6`, see the [0.1.0 notes](https://github.com/cmpadden/yam/blob/v0.2.0/CHANGELOG.md#010---2026-12-14) as well.

### Added

- Toggle a window sidebar with `Ctrl-a t` and customize its width and row format. The sidebar hides when the pane layout needs the space.
- Customize keyboard pane resizing with `pane-resize-step` and the terminal title with `terminal-title-format`.
- Preserve OSC 8 hyperlinks on terminals that support them.
- Show a notice when attaching to a daemon running a different or unknown build. Installing a new binary does not upgrade running daemons.

### Changed

- **Session command migration:** Bare `yam` always creates a new session. Use `yam attach` to reconnect to the only live session, or `yam attach <name-or-id>` to select a live or saved session. `yam session attach` remains an alias.
- Interactive session creation and attachment are blocked from inside a yam pane. Use another terminal or detach first; control commands still work inside panes.
- Add per-command CLI help and style interactive reports without changing redirected output. Keep the selected window visible in the picker and show configured shortcuts in the picker, session details, and copy mode.

### Fixed

- Delete sessions without waiting for an attached terminal to consume pending output.
- Inherit the focused shell's working directory on macOS and Linux when splitting without an explicit `cwd`, even without shell integration.
- Number temporary pane labels in layout order without changing stable pane IDs.

## [0.1.0] - 2026-12-14

### Added

- Extended copy mode with Vim word motions (`w`, `W`, `b`, `B`, `e`, `E`, `ge`), full-page scrolling (`Ctrl-b` / `Ctrl-f`), selection anchor swapping (`o`), incremental scrollback search (`/` with `n` / `N` navigation), and OSC 133 shell prompt jumping (`[` / `]`).
- Synchronized output support (DEC mode 2026): yam holds mid-frame pane redraws within a bounded deadline and wraps outer terminal updates in synchronized output transactions to reduce flicker.
- Forward pane cursor shapes and blinking via DECSCUSR, hide the physical cursor when a pane is scrolled into history, and render styled underline variants (single, double, curly, dotted, dashed) with underline colors.
- Bracketed paste encoding (DEC mode 2004) and control-byte sanitization when pasting from yam's paste buffer (`Ctrl-a ]`).
- Terminal identity and query responses for pane programs (`XTVERSION`, `XTGETTCAP` terminfo name, CSI 14/16/18/19t size reports, and device attributes).
- Live pane effects: inherit the focused pane's working directory (OSC 7/9/1337) on splits when no explicit `cwd` is set, forward pane bells, show OSC 9/777 desktop notifications as timed notices, accept bounded OSC 52/5522 clipboard writes into yam's paste buffer, and display focused pane title, OSC 7501 program status, and terminal memory usage in the session-details modal.
- Idle incremental scrollback compression for quiet panes and bounded per-pane scrollback memory limits.

### Changed

- Unified `yam session attach <name-or-id>` to attach live sessions or recover saved workspace snapshots automatically into fresh shells, replacing the separate `yam session restore` subcommand.
- Upgraded the bundled emulation engine to stable `libghostty-vt` 1.1.0 and moved the build toolchain requirement to Zig 0.17 (0.17.1 in the Nix flake); removed `mise` configuration in favor of the pinned Nix flake.
- Made copy-mode selection anchors durable across live pane output, scrolling, and resize.

### Fixed

- Fixed nested pane closure so removing a leaf inside a nested split preserves sibling subtrees instead of dropping them from the layout tree.
- Fixed overlays painted across double-width CJK or emoji glyphs so partial overwrites never leave orphaned wide-cell leads or tails.
- Retained the trailing newline on linewise copy-mode yanks, including when the final selected row is blank, and kept the logical cursor aligned with the linewise endpoint.
- Retained render-state caches across pane resizes instead of reallocating them.

## [0.0.6] - 2026-10-11

### Fixed

- Prevent duplicate pane-exit events from repeatedly closing an already reaped pane.

### Changed

- Pin builds to Zig 0.16.0 and document mise setup; Zig 0.17 is currently incompatible with bundled Ghostty build dependencies.

## [0.0.5] - 2026-10-11

### Fixed

- Build successfully with Zig 0.16 and the Xcode 27/macOS SDK, without requiring a local Zig toolchain patch.

## [0.0.4] - 2026-10-07

### Added

- Recover committed mux state after daemon failure from a flushed transaction journal and checkpoint, or rebuild it from complete new-format history when the checkpoint is missing or corrupt. Restored workspaces recreate fresh shells; they do not restore former processes or terminal contents.
- Add retry-safe durable request envelopes for supported window and pane mutations, retaining outcomes with the committed changes so identical retries remain safe across daemon restarts.

### Fixed

- Prevent pane shells from inheriting daemon sockets, so prefix-d detach completes instead of hanging after sessions have created panes or windows.

## [0.0.3] - 2026-09-30

### Added

- Add Bash completion for yam commands, options, and live session/window/pane IDs.
- Add a prefix-Shift-S command to manually save a session snapshot, with visible success or failure feedback.

### Fixed

- Fix prefix-d detach so the client restores the terminal instead of hanging after the daemon closes its socket.

## [0.0.2] - 2026-09-25

### Added

- Added `yam --version` to display the installed build version.
- Added daemon-backed scripting commands to inspect and detach sessions; list, create, focus, rename, and close windows; and list, split, focus, close, resize, or send stdin bytes to panes. Commands can target explicit session, window, and pane IDs without taking over an attached terminal.
- Added failure details to the session-details modal when yam tolerates connection, pane-input, or pane-launch errors.

### Changed

- Centralized configurable actions so binding names, defaults, and labels agree; the session-details modal now shows configured bindings.
- Made session geometry updates transactional across layout, pane sizes, and presentation state.

### Fixed

- Improved reliability of terminal updates over local sockets, including partial writes and large presentation frames, and ensured the display fully redraws after a pane exit changes windows.
- Validate saved workspace layout graphs before restoring them, reject malformed checkpoints, and preserve event sequence continuity after a restored session resumes durable logging.
- Retry failed lifecycle-state publication and surface persistent failures for inspection.

### Security

- Hardened runtime and durable-state file handling against symlink and path replacement races, and retain ownership and regular-file validation while reading checkpoints and journals.
- Refuse to replace an existing socket path unless it has first been confirmed stale and owner-owned.

## [0.0.1] - 2026-09-19

yam's initial experimental release.

### Added

- PTY-backed terminal multiplexing with windows, split panes, pane focus, resizing, renaming, and a window picker.
- Durable sessions that can be listed, attached, deleted, and inspected through retained event logs.
- Workspace snapshots that restore window layouts, names, split geometry, and focus into fresh shell panes.
- Vim-style copy mode with scrolling, linear/line/rectangular selection, yanking, and pasting from yam's paste buffer.
- Configurable prefix and modal bindings, pane-launch bindings, default shell/command, and terminal-theme-compatible UI colors.
- Pane labels and a session-details modal with a bindings reference.

### Security

- Owner-only session runtime files and Unix sockets; attachments from other users are rejected.
