#include "vt_snapshot.h"

#include <ghostty/vt.h>
#include <string.h>

static ZmuxColor color_from_style(GhosttyStyleColor color) {
  ZmuxColor result = { .tag = ZMUX_COLOR_DEFAULT };
  if (color.tag == GHOSTTY_STYLE_COLOR_PALETTE) {
    result.tag = ZMUX_COLOR_PALETTE;
    result.palette = color.value.palette;
  } else if (color.tag == GHOSTTY_STYLE_COLOR_RGB) {
    result.tag = ZMUX_COLOR_RGB;
    result.r = color.value.rgb.r;
    result.g = color.value.rgb.g;
    result.b = color.value.rgb.b;
  }
  return result;
}

size_t zmux_vt_snapshot(void *opaque_terminal, uint16_t columns, uint16_t rows,
                        ZmuxCell *out, size_t capacity) {
  if (!opaque_terminal || !out || capacity < (size_t)columns * rows) return 0;
  memset(out, 0, (size_t)columns * rows * sizeof(*out));

  GhosttyTerminal terminal = opaque_terminal;
  GhosttyRenderState state = NULL;
  GhosttyRenderStateRowIterator iterator = NULL;
  GhosttyRenderStateRowCells cells = NULL;
  if (ghostty_render_state_new(NULL, &state) != GHOSTTY_SUCCESS ||
      ghostty_render_state_row_iterator_new(NULL, &iterator) != GHOSTTY_SUCCESS ||
      ghostty_render_state_row_cells_new(NULL, &cells) != GHOSTTY_SUCCESS ||
      ghostty_render_state_update(state, terminal) != GHOSTTY_SUCCESS ||
      ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR,
                               &iterator) != GHOSTTY_SUCCESS) {
    ghostty_render_state_row_cells_free(cells);
    ghostty_render_state_row_iterator_free(iterator);
    ghostty_render_state_free(state);
    return 0;
  }

  uint16_t y = 0;
  while (y < rows && ghostty_render_state_row_iterator_next(iterator)) {
    if (ghostty_render_state_row_get(iterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS,
                                     &cells) == GHOSTTY_SUCCESS) {
      uint16_t x = 0;
      while (x < columns && ghostty_render_state_row_cells_next(cells)) {
        ZmuxCell *cell = &out[(size_t)y * columns + x];
        GhosttyCell raw = 0;
        GhosttyCellWide wide = GHOSTTY_CELL_WIDE_NARROW;
        (void)ghostty_render_state_row_cells_get(cells,
            GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw);
        (void)ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &wide);
        cell->kind = wide == GHOSTTY_CELL_WIDE_SPACER_TAIL ? ZMUX_CELL_WIDE_TAIL : ZMUX_CELL_TEXT;

        uint32_t length = 0;
        (void)ghostty_render_state_row_cells_get(cells,
            GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN, &length);
        if (length <= ZMUX_MAX_GRAPHEME_CODEPOINTS) {
          // The public libghostty API requires a buffer large enough for the
          // entire grapheme; bounded clusters fit without truncation.
          (void)ghostty_render_state_row_cells_get(cells,
              GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF, cell->codepoints);
          cell->grapheme_len = (uint8_t)length;
        } else {
          // Do not fabricate an invalid partial combining sequence. Preserve
          // the base codepoint and make the loss explicit until R1's owned
          // grapheme arena removes this fixed bridge limit.
          (void)ghostty_cell_get(raw, GHOSTTY_CELL_DATA_CODEPOINT, &cell->codepoints[0]);
          cell->grapheme_len = 1;
          cell->grapheme_truncated = true;
        }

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
          cell->background = (ZmuxColor){ .tag = ZMUX_COLOR_PALETTE, .palette = index };
        } else if (content_tag == GHOSTTY_CELL_CONTENT_BG_COLOR_RGB) {
          GhosttyColorRgb rgb = {0};
          (void)ghostty_cell_get(raw, GHOSTTY_CELL_DATA_COLOR_RGB, &rgb);
          cell->background = (ZmuxColor){ .tag = ZMUX_COLOR_RGB, .r = rgb.r, .g = rgb.g, .b = rgb.b };
        }
        x++;
      }
    }
    y++;
  }

  ghostty_render_state_row_cells_free(cells);
  ghostty_render_state_row_iterator_free(iterator);
  ghostty_render_state_free(state);
  return (size_t)columns * rows;
}
