#include "vt_snapshot.h"

#include <ghostty/vt.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

struct YamVtRenderCache {
  GhosttyRenderState state;
  GhosttyRenderStateRowIterator iterator;
  GhosttyRenderStateRowCells cells;
};

static YamColor color_from_style(GhosttyStyleColor color) {
  YamColor result = { .tag = YAM_COLOR_DEFAULT };
  if (color.tag == GHOSTTY_STYLE_COLOR_PALETTE) {
    result.tag = YAM_COLOR_PALETTE;
    result.palette = color.value.palette;
  } else if (color.tag == GHOSTTY_STYLE_COLOR_RGB) {
    result.tag = YAM_COLOR_RGB;
    result.r = color.value.rgb.r;
    result.g = color.value.rgb.g;
    result.b = color.value.rgb.b;
  }
  return result;
}

static YamUnderline underline_from_style(GhosttyStyle style) {
  switch (GHOSTTY_STYLE_UNDERLINE(style)) {
    case GHOSTTY_SGR_UNDERLINE_SINGLE: return YAM_UNDERLINE_SINGLE;
    case GHOSTTY_SGR_UNDERLINE_DOUBLE: return YAM_UNDERLINE_DOUBLE;
    case GHOSTTY_SGR_UNDERLINE_CURLY: return YAM_UNDERLINE_CURLY;
    case GHOSTTY_SGR_UNDERLINE_DOTTED: return YAM_UNDERLINE_DOTTED;
    case GHOSTTY_SGR_UNDERLINE_DASHED: return YAM_UNDERLINE_DASHED;
    default: return YAM_UNDERLINE_NONE;
  }
}

YamVtRenderCache *yam_vt_render_cache_new(void) {
  YamVtRenderCache *cache = calloc(1, sizeof(*cache));
  if (!cache) return NULL;
  if (ghostty_render_state_new(NULL, &cache->state) != GHOSTTY_SUCCESS ||
      ghostty_render_state_row_iterator_new(NULL, &cache->iterator) != GHOSTTY_SUCCESS ||
      ghostty_render_state_row_cells_new(NULL, &cache->cells) != GHOSTTY_SUCCESS) {
    yam_vt_render_cache_free(cache);
    return NULL;
  }
  return cache;
}

void yam_vt_render_cache_free(YamVtRenderCache *cache) {
  if (!cache) return;
  ghostty_render_state_row_cells_free(cache->cells);
  ghostty_render_state_row_iterator_free(cache->iterator);
  ghostty_render_state_free(cache->state);
  free(cache);
}

bool yam_vt_render_cache_mark_full_dirty(YamVtRenderCache *cache) {
  if (!cache || !cache->state) return false;
  const GhosttyRenderStateDirty dirty = GHOSTTY_RENDER_STATE_DIRTY_FULL;
  return ghostty_render_state_set(cache->state, GHOSTTY_RENDER_STATE_OPT_DIRTY,
                                  &dirty) == GHOSTTY_SUCCESS;
}

static bool cache_iterator(YamVtRenderCache *cache) {
  return cache &&
      ghostty_render_state_get(cache->state, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR,
                               &cache->iterator) == GHOSTTY_SUCCESS;
}

size_t yam_vt_snapshot_dirty_grapheme_bytes(YamVtRenderCache *cache,
                                             void *opaque_terminal,
                                             uint16_t columns,
                                             uint16_t rows) {
  if (!cache || !opaque_terminal ||
      ghostty_render_state_update(cache->state, opaque_terminal) != GHOSTTY_SUCCESS ||
      !cache_iterator(cache)) return SIZE_MAX;

  size_t total = 0;
  uint16_t y = 0;
  while (ghostty_render_state_row_iterator_next_dirty(cache->iterator, &y)) {
    if (y >= rows ||
        ghostty_render_state_row_get(cache->iterator,
          GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &cache->cells) != GHOSTTY_SUCCESS) continue;
    uint16_t x = 0;
    while (x++ < columns && ghostty_render_state_row_cells_next(cache->cells)) {
      GhosttyBuffer buffer = {0};
      const GhosttyResult result = ghostty_render_state_row_cells_get(
          cache->cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &buffer);
      if (result != GHOSTTY_SUCCESS && result != GHOSTTY_OUT_OF_SPACE) return SIZE_MAX;
      if (buffer.len > SIZE_MAX - total) return SIZE_MAX;
      total += buffer.len;
    }
  }
  return total;
}

bool yam_vt_snapshot_dirty(YamVtRenderCache *cache, uint16_t columns,
                           uint16_t rows, YamVtSnapshot *snapshot) {
  if (!cache || !snapshot || !snapshot->cells || !snapshot->dirty_rows ||
      snapshot->cell_capacity < (size_t)columns * rows ||
      snapshot->dirty_rows_capacity < rows) return false;
  memset(snapshot->dirty_rows, 0, rows);
  snapshot->grapheme_len = 0;
  if (!cache_iterator(cache)) return false;

  uint16_t y = 0;
  while (ghostty_render_state_row_iterator_next_dirty(cache->iterator, &y)) {
    if (y >= rows ||
        ghostty_render_state_row_get(cache->iterator,
          GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &cache->cells) != GHOSTTY_SUCCESS) continue;
    snapshot->dirty_rows[y] = 1;
    uint16_t x = 0;
    while (x < columns && ghostty_render_state_row_cells_next(cache->cells)) {
      YamCell *cell = &snapshot->cells[(size_t)y * columns + x];
      GhosttyCell raw = 0;
      GhosttyCellWide wide = GHOSTTY_CELL_WIDE_NARROW;
      (void)ghostty_render_state_row_cells_get(cache->cells,
          GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw);
      (void)ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &wide);
      cell->kind = wide == GHOSTTY_CELL_WIDE_SPACER_TAIL ? YAM_CELL_WIDE_TAIL : YAM_CELL_TEXT;

      GhosttyBuffer grapheme = {
          .ptr = snapshot->grapheme_bytes ? snapshot->grapheme_bytes + snapshot->grapheme_len : NULL,
          .cap = snapshot->grapheme_capacity - snapshot->grapheme_len,
      };
      if (ghostty_render_state_row_cells_get(cache->cells,
          GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &grapheme) != GHOSTTY_SUCCESS ||
          grapheme.len > UINT32_MAX || snapshot->grapheme_len > UINT32_MAX) return false;
      cell->grapheme_offset = (uint32_t)snapshot->grapheme_len;
      cell->grapheme_len = (uint32_t)grapheme.len;
      snapshot->grapheme_len += grapheme.len;

      GhosttyStyle style = {0};
      (void)ghostty_render_state_row_cells_get(cache->cells,
          GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style);
      cell->foreground = color_from_style(style.fg_color);
      cell->background = color_from_style(style.bg_color);
      cell->underline_color = color_from_style(style.underline_color);
      cell->bold = (style.flags & GHOSTTY_STYLE_FLAG_BOLD) != 0;
      cell->dim = (style.flags & GHOSTTY_STYLE_FLAG_FAINT) != 0;
      cell->italic = (style.flags & GHOSTTY_STYLE_FLAG_ITALIC) != 0;
      cell->underline = underline_from_style(style);
      cell->inverse = (style.flags & GHOSTTY_STYLE_FLAG_INVERSE) != 0;
      cell->invisible = (style.flags & GHOSTTY_STYLE_FLAG_INVISIBLE) != 0;
      cell->strikethrough = (style.flags & GHOSTTY_STYLE_FLAG_STRIKETHROUGH) != 0;
      cell->selected = false;

      GhosttyCellContentTag content_tag = GHOSTTY_CELL_CONTENT_CODEPOINT;
      (void)ghostty_cell_get(raw, GHOSTTY_CELL_DATA_CONTENT_TAG, &content_tag);
      (void)ghostty_render_state_row_cells_get(cache->cells,
          GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_SELECTED, &cell->selected);
      if (content_tag == GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE) {
        GhosttyColorPaletteIndex index = 0;
        (void)ghostty_cell_get(raw, GHOSTTY_CELL_DATA_COLOR_PALETTE, &index);
        cell->background = (YamColor){ .tag = YAM_COLOR_PALETTE, .palette = index };
      } else if (content_tag == GHOSTTY_CELL_CONTENT_BG_COLOR_RGB) {
        GhosttyColorRgb rgb = {0};
        (void)ghostty_cell_get(raw, GHOSTTY_CELL_DATA_COLOR_RGB, &rgb);
        cell->background = (YamColor){ .tag = YAM_COLOR_RGB, .r = rgb.r, .g = rgb.g, .b = rgb.b };
      }
      x++;
    }
  }
  ghostty_render_state_clean(cache->state);
  return true;
}

/* Compatibility wrappers retain the original standalone snapshot API. */
size_t yam_vt_snapshot_grapheme_bytes(void *terminal, uint16_t columns,
                                       uint16_t rows) {
  YamVtRenderCache *cache = yam_vt_render_cache_new();
  if (!cache) return SIZE_MAX;
  const size_t result = yam_vt_snapshot_dirty_grapheme_bytes(cache, terminal, columns, rows);
  yam_vt_render_cache_free(cache);
  return result;
}

bool yam_vt_snapshot(void *terminal, uint16_t columns, uint16_t rows,
                      YamVtSnapshot *snapshot) {
  YamVtRenderCache *cache = yam_vt_render_cache_new();
  if (!cache) return false;
  if (yam_vt_snapshot_dirty_grapheme_bytes(cache, terminal, columns, rows) == SIZE_MAX) {
    yam_vt_render_cache_free(cache);
    return false;
  }
  uint8_t *temporary_rows = NULL;
  if (!snapshot->dirty_rows) {
    temporary_rows = calloc(rows, 1);
    if (!temporary_rows) { yam_vt_render_cache_free(cache); return false; }
    snapshot->dirty_rows = temporary_rows;
    snapshot->dirty_rows_capacity = rows;
  }
  const bool result = yam_vt_snapshot_dirty(cache, columns, rows, snapshot);
  if (temporary_rows) { snapshot->dirty_rows = NULL; snapshot->dirty_rows_capacity = 0; free(temporary_rows); }
  yam_vt_render_cache_free(cache);
  return result;
}
