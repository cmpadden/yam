# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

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
