# zmux research

These documents record the initial design before implementation creates constraints.

| Document | Purpose |
| --- | --- |
| [01-architecture.md](01-architecture.md) | Runtime components, ownership boundaries, and data flow. |
| [02-decisions.md](02-decisions.md) | Decisions made now, assumptions, and questions to validate. |
| [03-prototype-design.md](03-prototype-design.md) | Narrow MVP, milestones, interfaces, and acceptance criteria. |

## Scope of this research

zmux is a new Zig multiplexer with tmux-like concepts, not initially a source-level tmux fork or drop-in replacement. The first technical bet is that a libghostty-backed terminal-state adapter lets zmux own composition and reliably render mux UI—especially pane labels—after application content.

The libghostty API is evolving. The prototype must pin a known revision and keep all dependency-specific code inside `src/vt/ghostty.zig` (or a similarly narrow adapter) once integration begins.
