# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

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
