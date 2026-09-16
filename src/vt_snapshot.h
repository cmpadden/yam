#ifndef ZMUX_VT_SNAPSHOT_H
#define ZMUX_VT_SNAPSHOT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// C-compatible semantic cell data exported from the libghostty boundary.
// Palette indices intentionally remain indices; the outer ANSI renderer, not
// libghostty, decides how to serialize them for the attached terminal.
typedef enum {
  ZMUX_COLOR_DEFAULT,
  ZMUX_COLOR_PALETTE,
  ZMUX_COLOR_RGB,
} ZmuxColorTag;

typedef struct {
  ZmuxColorTag tag;
  uint8_t palette;
  uint8_t r;
  uint8_t g;
  uint8_t b;
} ZmuxColor;

typedef enum {
  ZMUX_CELL_TEXT,
  ZMUX_CELL_WIDE_TAIL,
} ZmuxCellKind;

#define ZMUX_MAX_GRAPHEME_CODEPOINTS 16

typedef struct {
  // A complete bounded grapheme cluster. libghostty permits arbitrary
  // grapheme length, so a future arena-backed snapshot will remove this cap;
  // the bridge never silently treats combining codepoints as separate cells.
  uint32_t codepoints[ZMUX_MAX_GRAPHEME_CODEPOINTS];
  uint8_t grapheme_len;
  bool grapheme_truncated;
  ZmuxCellKind kind;
  ZmuxColor foreground;
  ZmuxColor background;
  bool bold;
  bool dim;
  bool italic;
  bool underline;
  bool inverse;
  bool invisible;
  bool strikethrough;
} ZmuxCell;

/// Extract every visible cell from a libghostty terminal into caller-owned
/// row-major storage. `capacity` must be at least columns * rows. Returns the
/// number of cells written, or 0 on an invalid/error result.
size_t zmux_vt_snapshot(void *terminal, uint16_t columns, uint16_t rows,
                        ZmuxCell *out, size_t capacity);

#endif
