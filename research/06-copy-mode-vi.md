# Copy mode: Vim cursor and selection research

## Goal

Replace Yam's current read-only `prefix-[` scroll mode with a tmux-inspired
copy mode using Vim navigation and selection. The initial target is a focused
pane's primary-screen scrollback:

- `prefix-[` enters copy mode without sending input to the pane;
- a visible Yam-owned cursor moves through the pane viewport and scrollback;
- Vim movement updates that cursor;
- `v` or Space begins a linear selection, `V` selects a line, and `Ctrl-v`
toggles a rectangular selection;
- Return copies and exits; `q` exits without copying; Escape clears an active
selection first;
- copying should first produce a Yam paste buffer, with system-clipboard
integration a separately gated policy.

This is research only. No runtime behavior or API has changed.

## What tmux does

tmux calls this *copy mode*. `copy-mode` is bound to `[` in the prefix table,
so the familiar entry gesture is `prefix-[`. Copy mode uses either the
`copy-mode` or `copy-mode-vi` key table according to `mode-keys`; vi mode is
the relevant model for Yam.

The tmux 3.7c manual and its `copy-mode-vi` table establish this useful core:

| Intent | tmux vi binding | Proposed Yam MVP |
| --- | --- | --- |
| Enter | `prefix-[` | retain `prefix-[` |
| Move | `h` `j` `k` `l` (also arrows) | `h` `j` `k` `l`; arrows may be aliases |
| Line start/end | `0` `$` `^` | `0` and `$`; defer `^` |
| Page | `Ctrl-b` / `Ctrl-f` | page up/down; aliases may include PgUp/PgDn |
| Half page | `Ctrl-u` / `Ctrl-d` | retain current behavior |
| History top/bottom | `g` / `G` | include |
| Begin selection | Space (tmux default); `v` is commonly user-bound | bind both Space and `v` by default |
| Line selection | `V` | include |
| Rectangle selection | `Ctrl-v` | include |
| Copy and exit | Return | include |
| Cancel mode | `q` or `Ctrl-c` | include |
| Clear selection | Escape / `Ctrl-[` | include; remain in mode |
| Search | `/`, `?`, `n`, `N` | defer until cursor/selection is correct |
| Word/motion grammar | `w`, `b`, `e`, counts, `fFtT`, `%` | defer |

Important tmux distinctions to preserve:

1. Copy mode has a **logical cursor**, independent of the application's live
   terminal cursor. It is rendered while the application cursor is hidden.
2. The selection endpoints are inclusive and can be reversed. `o` changes
   which endpoint moves in tmux; this is useful but not MVP-critical.
3. Escape clears a selection; it does not necessarily leave copy mode. `q`
   cancels the mode. Return copies the selection and leaves mode.
4. Copy-mode navigation can move the viewport as the logical cursor reaches an
   edge. It is not merely a scroll offset with no cursor.
5. tmux uses paste buffers as its primary copied-text abstraction. System
   clipboard output is configurable (`set-clipboard`, `copy-command`, or
   explicit copy-pipe bindings), rather than inherent to selection semantics.

The local tmux installation (`tmux 3.7c`) confirms the shipped vi table. Its
copy target may be locally customized (for example, `pbcopy`), so the design
should use the command semantics and not copy machine-local clipboard bindings
as product defaults.

## Current Yam gap

`src/server.zig` has `UiState.scrolling` and an unsigned `scroll_offset`.
`prefix-[` opens it, `j`/`k` and `Ctrl-u`/`Ctrl-d` call
`Handle.scroll`, and `q`/Escape/Return returns to the bottom. It deliberately
hides the physical cursor and overlays a bottom-row status line. There is:

- no independent copy cursor or desired column;
- no selection state or selection rendering;
- no text formatter/copy destination;
- no key decoder for arrow, PageUp, or modified keys;
- no mouse input protocol;
- no clipboard/paste-buffer subsystem.

This makes copy mode a new UI state, not a small extension of the current
scroll offset. `scroll` can be retired or retained as an explicit read-only
mode, but its bindings must not ambiguously coexist with copy mode.

## libghostty capability assessment

The pinned public C API is sufficient for a robust implementation if its
lifetime rules are followed.

### Cursor addressing and durable endpoints

`ghostty_terminal_grid_ref` resolves a `GhosttyPoint` in active, viewport,
screen, or history coordinate space to an **untracked** `GhosttyGridRef`.
Untracked references become invalid on the next terminal mutation. They cannot
be stored across PTY output, viewport scrolling, resize, or selection updates.

`ghostty_terminal_grid_ref_track` creates a `GhosttyTrackedGridRef` that tracks
its cell through scrolling, scrollback pruning, and resize/reflow. The API
documentation explicitly identifies tracked references as suitable for
selections, search state, and marks. A tracked ref can become valueless after
its content is pruned/reset, so Yam must check it before use and have a defined
fallback (usually clear selection and clamp the cursor).

Recommendation: each active copy mode owns two tracked refs:

- **cursor/end**: the movable logical cursor; and
- **anchor**: allocated when selection starts.

The cursor ref is also the selection's end. When no selection is active, only
one tracked ref is needed. This is preferable to representing a scrollback
position as an integer offset because offsets are unstable under incoming
output and scrollback pruning.

### Installing and rendering selection

`GhosttySelection` accepts inclusive start/end refs and a `rectangle` flag.
`GHOSTTY_TERMINAL_OPT_SELECTION` copies the supplied snapshot immediately into
terminal-owned tracked state; passing null clears it. The render-state API can
then expose either a row-local inclusive selection range
(`GHOSTTY_RENDER_STATE_ROW_DATA_SELECTION`) or a per-cell selected flag.

This points to a clean division:

1. Yam owns copy-mode interaction state and computes/updates selection.
2. Ghostty owns selection membership over wide cells, wrapped rows, and
   scrollback-aware grid references.
3. Yam's snapshot bridge reads row selection ranges and maps them into
   `frame.Cell` presentation (for example, inverse style) before composing the
   cursor overlay.

The existing bridge (`src/vt_snapshot.c`) currently reads only cells/styles.
It will need to capture row selections even on selection-only changes. Calling
`ghostty_terminal_set(...SELECTION...)` should dirty the relevant render state;
this must be verified by a focused C/Zig test. If it does not, Yam must
explicitly damage the old and new visible selection rows.

Wide-cell policy must be tested: a selected leading or trailing column of a
wide grapheme must render as one coherent highlighted glyph. The frame already
models `wide_tail`; do not independently invert or extract tail text.

### Extracting copied text

`ghostty_terminal_selection_format_buf`/`_alloc` formats either a supplied
selection or the active terminal selection. It supports plain, VT, and HTML
formats. For terminal-copy semantics, its documentation recommends plain text
with `unwrap = true` and `trim = true`; this removes soft-wrap newlines and
trailing whitespace. Use a caller-sized buffer first so Yam controls allocation
and limits.

Recommended MVP result: format as plain text into a bounded Yam-owned paste
buffer, then clear terminal selection and leave copy mode. Do not rebuild text
from the rendered `frame.Frame`: that would mishandle scrollback, soft wraps,
wide graphemes, and selection semantics that Ghostty already provides.

### Alternative implementation path

Ghostty also provides `ghostty_terminal_selection_adjust` (left/right/up/down,
home/end/page, and line endpoints). It is useful for basic selection extension
but only mutates an untracked `GhosttySelection`; it cannot itself hold state
across terminal mutations. Its safest role is a short-lived helper inside one
serialized terminal operation. It does not eliminate the need for tracked refs
or a Yam cursor model.

Ghostty's selection-gesture API is valuable later for mouse drag, word/line
selection, deep press, and autoscroll. It is not the right primitive for
keyboard copy mode: keyboard navigation has a persistent Vim cursor and desired
column, not pointer gesture state.

## Recommended interaction model

### Entry and initialization

On `prefix-[`:

1. Resolve the focused pane's current visible cursor to a tracked grid ref. If
   its application cursor is hidden or is outside the viewport, use the
   bottom-most selectable viewport cell instead.
2. Record a desired column (`x`) separately for vertical motion.
3. Enter `.copy_mode`; hide the pane/application physical cursor.
4. Do **not** pause the PTY. Applications continue running and Ghostty keeps
   parsing output, as in tmux. The tracked ref follows normal grid changes.
5. Display a small mode/position overlay, but do not overwrite selected text.

The initial cursor choice needs an explicit product decision for alternate
screens (for example `vim`): tmux copy mode operates on a pane's history/view;
Yam should initially support whichever active screen Ghostty exposes and test
alternate-screen behavior before claiming parity.

### Movement and viewport synchronization

Every movement updates the tracked cursor endpoint, resolves it to a viewport
point when possible, and scrolls the Ghostty viewport only enough to keep it
visible. Horizontal movement crosses soft-wrapped rows using Ghostty's grid
semantics. Vertical movement retains `desired_x`, clamped only for the target
row; this avoids the familiar ragged-line cursor drift.

Movement while a selection is active moves the endpoint and reinstalls the
`GhosttySelection`. Movement without selection updates only the copy cursor.
At every update, Yam should render a **Yam-owned copy cursor** at the resolved
viewport cell. It should be a compositor overlay (likely an inverse cell or
block cursor), not a terminal escape cursor, so it remains correct across
partial frame updates and is distinguishable from selected cells.

### Selection actions

- Space / `v`: set anchor to the current cursor and begin a linear selection.
  Pressing again may either reset anchor (simple MVP) or stop selection (tmux
  has a separate `stop-selection` command); choose and document one.
- `V`: derive a Ghostty line selection at cursor (or derive line bounds and
  retain them as anchor/end) and retain line-selection behavior on later moves.
- `Ctrl-v`: toggle rectangle flag while maintaining endpoints. It must work for
  reversed endpoints.
- Escape: clear selection from Ghostty, free the anchor, retain the copy cursor
  and mode.
- Return: if selected, format and store text; then clear selection, free refs,
  scroll to bottom, and exit. With no selection, choose either no-op or exit;
  tmux's copy-and-cancel has no useful payload without a selection, so no-op is
  the safer initial behavior.
- `q`/`Ctrl-c`: clear selection, free refs, scroll bottom, and exit without
  copying.

### Copy destinations and privacy

Copy mode should not silently grant arbitrary pane content to an external
clipboard process. The initial destination should be an in-process bounded
paste buffer. Add a separate `prefix-]` paste command only when bracketed-paste
handling and payload limits are designed.

System clipboard support has transport-specific constraints:

- **In-process terminal client:** OSC 52 can ask the outer terminal emulator to
  set a clipboard, but it has size limits and security policy that differ by
  terminal and remote connection.
- **Daemon/socket client:** clipboard ownership belongs to the attached client,
  not the durable server. It should be a protocol capability/request, never an
  implicit server-side `pbcopy`/`xclip` process.
- **Pane-originated OSC 52:** this is distinct from Yam's copy action. Ghostty
  exposes clipboard callbacks for it, but forwarding/allowing it requires a
  documented security policy and is outside copy-mode MVP.

Use an explicit config policy such as `copy-destination = buffer` by default;
consider `clipboard` only after client capability negotiation, encoded-size
limits, and remote security behavior are tested.

## Input and rendering prerequisites

1. **Input decoder.** Current input dispatch is byte-oriented. `h/j/k/l` and
   ASCII control bindings work, but arrows, PageUp/PageDown, Shift, mouse, and
   bracketed paste are escape sequences. Add a bounded incremental outer-input
   decoder before advertising those bindings. It must distinguish a bare Escape
   from a sequence with an escape timeout and must never forward a partial
   sequence incorrectly to a pane.
2. **Mode state.** Replace `UiState.scrolling` with a tagged mode, e.g.
   `.normal`, `.rename`, `.picker`, `.pane_labels`, `.copy`, so copy-specific
   cursor/selection state cannot overlap accidentally with other overlays.
3. **Selection-aware snapshot.** Extend `YamCell` or snapshot row metadata with
   selection membership/range and compose a selection style after pane style.
   Preserve text style separately; do not mutate Ghostty styles.
4. **Copy cursor overlay.** Add a compositor overlay with precise damage for its
   previous and new cell. The existing `Overlay` contract already has damage,
   compose, and physical-cursor policy hooks; it should gain a copy-mode
   variant rather than special cases in `Server.render`.
5. **Tracked-ref bridge.** Keep libghostty handles and calls in C bridge code;
   expose narrow `pane.Handle` operations such as enter/move/select/clear/copy
   rather than leaking Ghostty types into server state. Yam can keep desired
   column and mode lifecycle in Zig while the bridge owns tracked-ref memory.
6. **Mouse (deferred).** Outer terminals must enable/report a mouse protocol;
   Yam must hit-test pane rectangles, decide when to consume versus encode and
   forward events to an application that has mouse tracking enabled, and map
   mouse coordinates through scrollback. This is a separate feature from
   keyboard copy mode. Ghostty has both mouse encoding and selection gestures
   to support it once the outer-input decoder exists.

## Phased implementation plan

### P1: cursor-only copy mode

- introduce tagged copy-mode state and a tracked cursor;
- enter with `prefix-[`; implement `hjkl`, `0`, `$`, `Ctrl-u/d`, `g/G`, and
  `q`;
- keep cursor visible with viewport scrolling; render copy cursor/position;
- retain no selection and no clipboard behavior.

Acceptance: continuous pane output, resize, and scrollback pruning never crash
or leave a stale cursor; exit restores live viewport/cursor.

### P2: linear and rectangular selection

- tracked anchor/end, Ghostty selection installation/clearing, selection-aware
  rendering;
- Space/`v`, `V`, `Ctrl-v`, Escape, Return;
- format into a bounded Yam paste buffer; add unit and PTY tests for wrapped,
  Unicode/combining, wide, blank, reversed, and rectangular selections.

Acceptance: copied text matches Ghostty's plain `unwrap+trim` formatting;
selection and copy cursor survive unrelated pane redraws.

### P3: search and motion grammar

- `/`, `?`, `n/N`; word motions and counts; desired-column tests;
- decide whether to expose configurable copy-mode bindings as a named table
  rather than dozens of `bind-*` fields. The config audit makes every current
  binding configurable; copy mode should start with a table abstraction to
  avoid repeating that mistake.

### P4: paste and client clipboard

- paste-buffer lifecycle/limits and bracketed paste;
- explicit client-mediated clipboard capability and policy; OSC 52 only where
  appropriate;
- no shell-command copy hook in the first version.

### P5: mouse and advanced parity

- drag/double/triple-click selection, autoscroll, wheel behavior, and pane
  hit-testing;
- `fFtT`, `%`, paragraphs, prompt navigation, marks, and endpoint switching.

## Open decisions to resolve before P1

1. Does `prefix-[` replace the existing scroll overlay or does Yam keep a
   separate read-only scroll mode?
2. How should a hidden/out-of-view application cursor determine copy-mode entry
   position?
3. Should copy mode follow live pane output or freeze its viewport until the
   user returns to bottom? tmux-like tracked-reference behavior is recommended,
   but needs behavior tests.
4. What visual treatment distinguishes copy cursor from selection while
   respecting theme colors and inverse application cells?
5. What maximum copied-text and paste-buffer size is safe, and what user-facing
   error should exceed it produce?
6. Should Return without an active selection copy a line, exit, or no-op?
7. How should alternate-screen applications and screen switches affect an
   active copy mode/selection?
8. What is the daemon client's authenticated clipboard protocol and policy?

## Sources

- tmux 3.7c local manual: **WINDOWS AND PANES / Copy mode** and
  `tmux list-keys -T copy-mode-vi` (inspected 2026-09-18). The manual describes
  copy-mode commands, Vim defaults, selection/copy semantics, and its
  `mode-keys` table selection.
- [tmux(1) online manual](https://man7.org/linux/man-pages/man1/tmux.1.html),
  copy-mode section (cross-check only; the local installed manual above is the
  version-specific primary reference used here).
- Pinned libghostty public headers:
  - `deps/ghostty/include/ghostty/vt/selection.h`
  - `deps/ghostty/include/ghostty/vt/grid_ref.h`
  - `deps/ghostty/include/ghostty/vt/point.h`
  - `deps/ghostty/include/ghostty/vt/render.h`
  - `deps/ghostty/include/ghostty/vt/terminal.h`
- Existing Yam implementation: `src/server.zig`, `src/pane.zig`,
  `src/pane_bridge.c`, `src/vt_snapshot.c`, `src/snapshot.zig`, and
  `src/compositor.zig`.
