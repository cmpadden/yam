#include "vt_snapshot.h"

#include <ghostty/vt.h>
#include <stdint.h>
#include <string.h>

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

static bool open_snapshot(void *opaque_terminal, GhosttyRenderState *state,
                          GhosttyRenderStateRowIterator *iterator,
                          GhosttyRenderStateRowCells *cells) {
  GhosttyTerminal terminal = opaque_terminal;
  *state = NULL;
  *iterator = NULL;
  *cells = NULL;
  return terminal &&
      ghostty_render_state_new(NULL, state) == GHOSTTY_SUCCESS &&
      ghostty_render_state_row_iterator_new(NULL, iterator) == GHOSTTY_SUCCESS &&
      ghostty_render_state_row_cells_new(NULL, cells) == GHOSTTY_SUCCESS &&
      ghostty_render_state_update(*state, terminal) == GHOSTTY_SUCCESS &&
      ghostty_render_state_get(*state, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR,
                               iterator) == GHOSTTY_SUCCESS;
}

static void close_snapshot(GhosttyRenderState state,
                           GhosttyRenderStateRowIterator iterator,
                           GhosttyRenderStateRowCells cells) {
  ghostty_render_state_row_cells_free(cells);
  ghostty_render_state_row_iterator_free(iterator);
  ghostty_render_state_free(state);
}

size_t yam_vt_snapshot_grapheme_bytes(void *terminal, uint16_t columns,
                                       uint16_t rows) {
  GhosttyRenderState state;
  GhosttyRenderStateRowIterator iterator;
  GhosttyRenderStateRowCells cells;
  if (!open_snapshot(terminal, &state, &iterator, &cells)) {
    close_snapshot(state, iterator, cells);
    return SIZE_MAX;
  }

  size_t total = 0;
  uint16_t y = 0;
  while (y++ < rows && ghostty_render_state_row_iterator_next(iterator)) {
    uint16_t x = 0;
    if (ghostty_render_state_row_get(iterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS,
                                     &cells) != GHOSTTY_SUCCESS) continue;
    while (x++ < columns && ghostty_render_state_row_cells_next(cells)) {
      GhosttyBuffer buffer = {0};
      GhosttyResult result = ghostty_render_state_row_cells_get(
          cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &buffer);
      if (result != GHOSTTY_SUCCESS && result != GHOSTTY_OUT_OF_SPACE) {
        close_snapshot(state, iterator, cells);
        return SIZE_MAX;
      }
      if (buffer.len > SIZE_MAX - total) {
        close_snapshot(state, iterator, cells);
        return SIZE_MAX;
      }
      total += buffer.len;
    }
  }

  close_snapshot(state, iterator, cells);
  return total;
}

bool yam_vt_snapshot(void *opaque_terminal, uint16_t columns, uint16_t rows,
                      YamVtSnapshot *snapshot) {
  if (!opaque_terminal || !snapshot || !snapshot->cells ||
      snapshot->cell_capacity < (size_t)columns * rows) return false;
  const size_t required = yam_vt_snapshot_grapheme_bytes(opaque_terminal, columns, rows);
  if (required == SIZE_MAX || snapshot->grapheme_capacity < required ||
      (required && !snapshot->grapheme_bytes)) return false;

  memset(snapshot->cells, 0, (size_t)columns * rows * sizeof(*snapshot->cells));
  snapshot->grapheme_len = 0;

  GhosttyRenderState state;
  GhosttyRenderStateRowIterator iterator;
  GhosttyRenderStateRowCells cells;
  if (!open_snapshot(opaque_terminal, &state, &iterator, &cells)) {
    close_snapshot(state, iterator, cells);
    return false;
  }

  uint16_t y = 0;
  while (y < rows && ghostty_render_state_row_iterator_next(iterator)) {
    uint16_t x = 0;
    if (ghostty_render_state_row_get(iterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS,
                                     &cells) == GHOSTTY_SUCCESS) {
      while (x < columns && ghostty_render_state_row_cells_next(cells)) {
        YamCell *cell = &snapshot->cells[(size_t)y * columns + x];
        GhosttyCell raw = 0;
        GhosttyCellWide wide = GHOSTTY_CELL_WIDE_NARROW;
        (void)ghostty_render_state_row_cells_get(cells,
            GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw);
        (void)ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &wide);
        cell->kind = wide == GHOSTTY_CELL_WIDE_SPACER_TAIL ? YAM_CELL_WIDE_TAIL : YAM_CELL_TEXT;

        GhosttyBuffer grapheme = {
            .ptr = snapshot->grapheme_bytes
                ? snapshot->grapheme_bytes + snapshot->grapheme_len : NULL,
            .cap = snapshot->grapheme_capacity - snapshot->grapheme_len,
        };
        if (ghostty_render_state_row_cells_get(cells,
            GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &grapheme) != GHOSTTY_SUCCESS ||
            grapheme.len > UINT32_MAX || snapshot->grapheme_len > UINT32_MAX) {
          close_snapshot(state, iterator, cells);
          return false;
        }
        cell->grapheme_offset = (uint32_t)snapshot->grapheme_len;
        cell->grapheme_len = (uint32_t)grapheme.len;
        snapshot->grapheme_len += grapheme.len;

        GhosttyStyle style = GHOSTTY_INIT_SIZED(GhosttyStyle);
        (void)ghostty_render_state_row_cells_get(cells,
            GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style);
        cell->foreground = color_from_style(style.fg_color);
        cell->background = color_from_style(style.bg_color);
        cell->bold = style.bold; cell->dim = style.faint; cell->italic = style.italic;
        cell->underline = style.underline != 0; cell->inverse = style.inverse;
        cell->invisible = style.invisible; cell->strikethrough = style.strikethrough;

        GhosttyCellContentTag content_tag = GHOSTTY_CELL_CONTENT_CODEPOINT;
        (void)ghostty_cell_get(raw, GHOSTTY_CELL_DATA_CONTENT_TAG, &content_tag);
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
    y++;
  }

  close_snapshot(state, iterator, cells);
  return true;
}
