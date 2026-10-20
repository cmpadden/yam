#ifndef YAM_PANE_BRIDGE_H
#define YAM_PANE_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

typedef struct YamPane YamPane;

/// One nonblocking write. Returns bytes written, 0 for EAGAIN/EWOULDBLOCK,
/// and -1 for a permanent error.

/// Spawn an interactive shell in a nonblocking PTY and create its libghostty
/// terminal. The returned object is owned by the caller.
ssize_t yam_fd_write_nonblocking(int fd, const uint8_t *bytes, size_t length);

/// Starts an interactive shell when command is NULL; otherwise runs command
/// through `shell -lc` in the pane's PTY.
YamPane *yam_pane_create(const char *shell, const char *command,
                         const char *working_directory, uint16_t columns,
                         uint16_t rows, const char *session_id);

/// Terminate the pane's process group, reap it, and release PTY/VT resources.
void yam_pane_destroy(YamPane *pane);

int yam_pane_fd(const YamPane *pane);
pid_t yam_pane_pid(const YamPane *pane);
void *yam_pane_terminal(const YamPane *pane);
void *yam_pane_render_cache(const YamPane *pane);

bool yam_pane_resize(YamPane *pane, uint16_t columns, uint16_t rows);
bool yam_pane_cursor(const YamPane *pane, uint16_t *x, uint16_t *y,
                     bool *visible);
uint64_t yam_pane_scroll(YamPane *pane, int64_t rows);
/// Read the primary codepoint from a viewport-local cell. Empty cells report
/// zero; false means the point could not be resolved.
bool yam_pane_codepoint(const YamPane *pane, uint16_t x, uint16_t y,
                        uint32_t *codepoint);
/// Install or clear an inclusive viewport-local selection. Coordinates outside
/// the visible pane are rejected. Rectangle controls block selection.
bool yam_pane_selection(YamPane *pane, uint16_t anchor_x, uint16_t anchor_y,
                        uint16_t cursor_x, uint16_t cursor_y, bool rectangle);
void yam_pane_clear_selection(YamPane *pane);
/// Format the active selection as plain text, unwrapping soft-wrapped lines
/// and trimming trailing whitespace. A linewise selection retains its final
/// row as a terminating newline. Caller frees with yam_pane_bytes_free.
bool yam_pane_selection_copy_alloc(YamPane *pane, bool linewise,
                                   uint8_t **bytes, size_t *length);
void yam_pane_bytes_free(uint8_t *bytes, size_t length);
void yam_pane_scroll_bottom(YamPane *pane);
bool yam_pane_scrollbar(const YamPane *pane, uint64_t *total, uint64_t *offset,
                        uint64_t *visible_rows);

/// Allocate a CRC-protected libghostty terminal snapshot. The caller owns the
/// returned Ghostty buffer and must release it with yam_pane_snapshot_free(),
/// passing the returned length.
bool yam_pane_snapshot_alloc(const YamPane *pane, uint8_t **bytes,
                             size_t *length);
void yam_pane_snapshot_free(uint8_t *bytes, size_t length);

ssize_t yam_pane_write(YamPane *pane, const uint8_t *bytes, size_t length);

/// Drain currently available PTY output into libghostty. Returns the byte
/// count, 0 for EOF, or -1 on error. EAGAIN/EWOULDBLOCK are reported as -2.
ssize_t yam_pane_drain(YamPane *pane);

/// Nonblocking process-state check. Returns true only for the call that
/// reaps the child; subsequent calls return false.
bool yam_pane_exited(YamPane *pane);

#endif
