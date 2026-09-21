# yam architecture: simplicity over convenience

yam should be simple in Rich Hickey's sense: decomplected, value-oriented,
explicit about time and effects, and small enough to understand locally.
"Simple" is not few lines, few types, or abstraction for its own sake.

These are binding design constraints for production code and reviews.

## 1. One fact, one authoritative representation

- A fact must have one owner and one canonical representation. Other forms are
  derived, cached, or transactional projections—not peers that must be kept in
  sync by convention.
- Session events are immutable facts. Derived session state, checkpoints,
  presentation buffers, registries, and help views must say what they derive
  from and when they are invalidated.
- Do not add a second parser, serializer, name table, default table, or
  user-facing description for the same data without either deriving it from the
  first or adding a test that proves they agree.
- Preserve the distinction between durable mux facts and process/terminal
  effects. Do not make raw terminal input durable merely to make replay easy.

## 2. Prefer values to places

- Model domain state as plain data and transformations as functions from old
  values to new values. A mutation is acceptable at an I/O, allocation, or
  ownership boundary—not as the default way to express domain logic.
- Make invalid states unrepresentable with enums/tagged unions and bounded
  types. Do not represent mutually exclusive modes with independent booleans.
- A speculative update must be prepared as a value and committed atomically, or
  leave the old value intact. Never expose a partially updated layout,
  attachment, checkpoint, or presentation.
- Stable identity is for things with continuity (live PTYs, sockets, retained
  sessions). Do not give incidental intermediate state an identity just because
  it is stored in a mutable container.

## 3. Keep time and effects at the edge

- Parse input, decide actions, transform domain state, render, and perform I/O
  as distinct steps. The core decision step should be testable without a TTY,
  socket, clock, filesystem, or process.
- Pass time, randomness, configuration, and cancellation explicitly into logic
  that depends on them. Do not read ambient time or configuration deep in hot
  paths or state transitions.
- Treat syscalls, C bridges, terminal escape output, process spawning, and
  durable writes as fallible boundary operations. Keep their wrappers narrow;
  keep policy in Zig domain code.
- If a failure is deliberately tolerated, make that choice observable through
  structured state, an event, or a defined recovery path. Never silently drop a
  hot-path error merely to preserve control flow.

## 4. Make behavior data-driven and closed where it is known

- Use a closed enum/union plus data tables for a known vocabulary: input
  actions, UI modes, protocol tags, journal kinds, and layout nodes.
- Put an action's identity, config name, defaults, and user-facing label in one
  registry. Parsers, dispatch, defaults, and help must consume that registry.
- Prefer `switch` over a closed domain to stringly typed condition chains.
  Introduce open registration only when third-party extension is an actual
  product requirement.
- Do not build a framework to remove a small repetition. Extract a named,
  concrete operation when it makes an invariant or ownership boundary clear.

## 5. Decomplect responsibilities

- A module should own one conceptual layer. Keep protocol framing separate from
  transport, durable state separate from runtime processes, layout separate
  from rendering, and rendering separate from terminal delivery.
- Event loops coordinate; they do not become the home for protocol parsing, UI
  state machines, session mutation, rendering policy, and lifecycle policy at
  once. Extract concrete steps with explicit inputs and outputs.
- Prefer a few composable data types and functions over a central object with
  unrelated state. If a struct accumulates independent state machines, split
  the state or introduce a value passed between stages.
- Avoid circular dependencies and preserve the leaf-module dependency graph.

## 6. Preserve boundedness and explain tradeoffs

- yam deliberately uses fixed maxima for windows, panes, nodes, frames, and
  protocol payloads. New work must preserve a clear bound on memory, queueing,
  input work, and recovery work—or document and test the new bound.
- Optimize only a measured hot path. Keep correctness, ownership, and a simple
  model ahead of micro-optimization; a bounded value copy is often preferable
  to a clever mutable protocol.
- Comments explain *why* an invariant, ordering, security check, or tradeoff
  exists. They do not narrate syntax.

## Review gate

Before merging a nontrivial change, answer these in the PR or code review:

1. What is the canonical data, and what is derived from it?
2. Which states are impossible by construction? Which transitions are atomic?
3. Where do time, I/O, allocation, and failures enter? Are tolerated failures
   observable?
4. Did this add a parallel table, parser, format, or state machine? If so, why
   can it not be derived or unified?
5. Is the new behavior bounded and independently testable?

When principles conflict, choose the design with fewer independent concepts and
fewer synchronization obligations—not the one with fewer lines today.
