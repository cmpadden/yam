# yam research

These documents record the initial design before implementation creates constraints.

| Document | Purpose |
| --- | --- |
| [01-architecture.md](01-architecture.md) | Runtime components, ownership boundaries, and data flow. |
| [02-decisions.md](02-decisions.md) | Decisions made now, assumptions, and questions to validate. |
| [03-prototype-design.md](03-prototype-design.md) | Narrow MVP, milestones, interfaces, and acceptance criteria. |
| [04-renderer-roadmap.md](04-renderer-roadmap.md) | Renderer correctness and optimization stages. |
| [durable-sessions-daemon-plan.md](durable-sessions-daemon-plan.md) | Durable daemon/client architecture plan. |
| [05-performance-evaluation.md](05-performance-evaluation.md) | Measured bottlenecks, architecture findings, and optimization roadmap. |
| [06-copy-mode-vi.md](06-copy-mode-vi.md) | Research and phased design for tmux-style Vim copy mode, selection, and copying. |

## Scope of this research

yam is a new Zig multiplexer with tmux-like concepts, not initially a source-level tmux fork or drop-in replacement. The first technical bet is that a libghostty-backed terminal-state adapter lets yam own composition and reliably render mux UI—especially pane labels—after application content.

The libghostty API is evolving. The prototype must pin a known revision and keep all dependency-specific code inside `src/vt/ghostty.zig` (or a similarly narrow adapter) once integration begins.
