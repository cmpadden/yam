#ifndef YAM_VT_SNAPSHOT_H
#define YAM_VT_SNAPSHOT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// C-compatible semantic cell data exported from the libghostty boundary.
// Palette indices intentionally remain indices; the outer ANSI renderer, not
// libghostty, decides how to serialize them for the attached terminal.
typedef enum {
  YAM_COLOR_DEFAULT,
  YAM_COLOR_PALETTE,
  YAM_COLOR_RGB,
} YamColorTag;

typedef struct {
  YamColorTag tag;
  uint8_t palette;
  uint8_t r;
  uint8_t g;
  uint8_t b;
} YamColor;

typedef enum {
  YAM_CELL_TEXT,
  YAM_CELL_WIDE_TAIL,
} YamCellKind;

typedef struct {
  // Offset and byte length into YamVtSnapshot.grapheme_bytes. This is UTF-8
  // and may represent an arbitrary-length combining/ZWJ grapheme cluster.
  uint32_t grapheme_offset;
  uint32_t grapheme_len;
  YamCellKind kind;
  YamColor foreground;
  YamColor background;
  bool bold;
  bool dim;
  bool italic;
  bool underline;
  bool inverse;
  bool invisible;
  bool strikethrough;
} YamCell;

typedef struct {
  YamCell *cells;
  size_t cell_capacity;
  uint8_t *grapheme_bytes;
  size_t grapheme_capacity;
  size_t grapheme_len;
} YamVtSnapshot;

/// Return the exact UTF-8 arena capacity required for the terminal's visible
/// cells, or SIZE_MAX if libghostty cannot provide a render-state snapshot.
/// Call this first, allocate the returned byte count, then call
/// yam_vt_snapshot().
size_t yam_vt_snapshot_grapheme_bytes(void *terminal, uint16_t columns,
                                       uint16_t rows);

/// Extract every visible cell into caller-owned row-major storage. `cells`
/// needs columns * rows entries; `grapheme_bytes` must have the capacity from
/// yam_vt_snapshot_grapheme_bytes(). Returns false for invalid capacity/API
/// errors. On success, `grapheme_len` is the number of bytes written.
bool yam_vt_snapshot(void *terminal, uint16_t columns, uint16_t rows,
                      YamVtSnapshot *snapshot);

#endif
