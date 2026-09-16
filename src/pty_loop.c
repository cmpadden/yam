#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <ghostty/vt.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/select.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <util.h>
#else
#include <pty.h>
#endif

#define PANE_COUNT 2
#define LABEL_TIMEOUT_MS 2000

static volatile sig_atomic_t resize_pending;
static volatile sig_atomic_t child_exit_pending;

struct Config {
    unsigned char prefix;
    uint8_t pane_border_color;
    uint8_t pane_active_border_color;
};

struct Pane;
static void pane_terminate_and_reap(struct Pane *pane);
static void pane_destroy(struct Pane *pane);

struct Pane {
    int pty_master;
    pid_t child;
    bool open;
    uint16_t columns;
    uint16_t rows;
    uint16_t x;
    GhosttyTerminal terminal;
    GhosttyRenderState render_state;
    GhosttyRenderStateRowIterator row_iterator;
    GhosttyRenderStateRowCells row_cells;
};

static bool parse_palette_color(const char *value, uint8_t *color) {
    // Match tmux's familiar `colour238` spelling while accepting modern
    // `color238` too. UI colors intentionally remain palette-indexed so the
    // outer terminal theme continues to own their final RGB values.
    const char *number = NULL;
    if (strncmp(value, "colour", 6) == 0) number = value + 6;
    else if (strncmp(value, "color", 5) == 0) number = value + 5;
    if (!number || !*number) return false;

    char *end = NULL;
    const long parsed = strtol(number, &end, 10);
    if (*end != '\0' || parsed < 0 || parsed > 255) return false;
    *color = (uint8_t)parsed;
    return true;
}

static void load_config(struct Config *config) {
    config->prefix = 0x01; // Ctrl-a
    // Match the local tmux defaults: fg=colour238 for both styles.
    config->pane_border_color = 238;
    config->pane_active_border_color = 238;

    const char *config_home = getenv("XDG_CONFIG_HOME");
    const char *home = getenv("HOME");
    char path[4096];
    if (config_home && config_home[0]) {
        (void)snprintf(path, sizeof(path), "%s/zmux/config", config_home);
    } else if (home && home[0]) {
        (void)snprintf(path, sizeof(path), "%s/.config/zmux/config", home);
    } else {
        return;
    }

    FILE *file = fopen(path, "r");
    if (!file) return; // A missing config is normal.

    char line[256];
    while (fgets(line, sizeof(line), file)) {
        char *key = line;
        while (isspace((unsigned char)*key)) key++;
        if (*key == '#' || *key == '\0') continue;
        char *equals = strchr(key, '=');
        if (!equals) continue;
        *equals = '\0';
        char *key_end = equals - 1;
        while (key_end >= key && isspace((unsigned char)*key_end)) *key_end-- = '\0';
        char *value = equals + 1;
        while (isspace((unsigned char)*value)) value++;
        char *value_end = value + strcspn(value, "\r\n#");
        *value_end = '\0';
        while (value_end > value && isspace((unsigned char)value_end[-1])) *--value_end = '\0';

        if (strcmp(key, "prefix") == 0) {
            if (strlen(value) == 6 && strncmp(value, "ctrl-", 5) == 0 &&
                value[5] >= 'a' && value[5] <= 'z') {
                config->prefix = (unsigned char)(value[5] - 'a' + 1);
            }
        } else if (strcmp(key, "pane-border") == 0) {
            (void)parse_palette_color(value, &config->pane_border_color);
        } else if (strcmp(key, "pane-active-border") == 0) {
            (void)parse_palette_color(value, &config->pane_active_border_color);
        }
    }
    (void)fclose(file);
}

static void on_winch(int signal_number) {
    (void)signal_number;
    resize_pending = 1;
}

static void on_sigchld(int signal_number) {
    (void)signal_number;
    child_exit_pending = 1;
}

static int write_all(int fd, const char *buffer, size_t length) {
    while (length != 0) {
        ssize_t written = write(fd, buffer, length);
        if (written > 0) {
            buffer += written;
            length -= (size_t)written;
            continue;
        }
        if (written < 0 && errno == EINTR) continue;
        return -1;
    }
    return 0;
}

static void move_cursor(uint16_t x, uint16_t y) {
    char sequence[32];
    const int length = snprintf(sequence, sizeof(sequence), "\033[%u;%uH", y + 1, x + 1);
    if (length > 0) (void)write_all(STDOUT_FILENO, sequence, (size_t)length);
}

static uint64_t monotonic_milliseconds(void) {
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) == -1) return 0;
    return (uint64_t)now.tv_sec * 1000 + (uint64_t)now.tv_nsec / 1000000;
}

static void write_pty(GhosttyTerminal terminal, void *userdata,
                      const uint8_t *data, size_t length) {
    (void)terminal;
    struct Pane *pane = userdata;
    if (pane->open) (void)write_all(pane->pty_master, (const char *)data, length);
}

static void pane_terminate_and_reap(struct Pane *pane) {
    if (pane->child <= 0) return;
    // forkpty makes the child the leader of its own terminal session/process
    // group. Kill the whole group so a shell cannot leave a foreground job
    // holding the PTY open when zmux exits.
    (void)kill(-pane->child, SIGHUP);
    (void)kill(-pane->child, SIGTERM);
    (void)kill(-pane->child, SIGKILL);
    (void)waitpid(pane->child, NULL, 0);
    pane->child = 0;
}

static void pane_destroy(struct Pane *pane) {
    if (pane->pty_master >= 0) (void)close(pane->pty_master);
    ghostty_render_state_row_cells_free(pane->row_cells);
    ghostty_render_state_row_iterator_free(pane->row_iterator);
    ghostty_render_state_free(pane->render_state);
    ghostty_terminal_free(pane->terminal);
    *pane = (struct Pane){ .pty_master = -1 };
}

static int pane_spawn(struct Pane *pane, const char *shell,
                      uint16_t columns, uint16_t rows) {
    *pane = (struct Pane){ .pty_master = -1 };
    const struct winsize size = { .ws_col = columns, .ws_row = rows };
    pane->child = forkpty(&pane->pty_master, NULL, NULL, &size);
    if (pane->child == -1) return -1;

    if (pane->child == 0) {
        // An explicit interactive flag is necessary: argv[0] is not prefixed
        // with '-'. Login-shell behavior is intentionally deferred because it
        // differs among shells and is not required for mux correctness.
        execl(shell, shell, "-i", (char *)NULL);
        _exit(127);
    }

    const int pty_flags = fcntl(pane->pty_master, F_GETFL);
    if (pty_flags < 0 || fcntl(pane->pty_master, F_SETFL, pty_flags | O_NONBLOCK) == -1) {
        pane_terminate_and_reap(pane);
        pane_destroy(pane);
        return -1;
    }

    pane->columns = columns;
    pane->rows = rows;
    pane->open = true;
    if (ghostty_terminal_new(NULL, &pane->terminal, columns, rows) != GHOSTTY_SUCCESS ||
        ghostty_render_state_new(NULL, &pane->render_state) != GHOSTTY_SUCCESS ||
        ghostty_render_state_row_iterator_new(NULL, &pane->row_iterator) != GHOSTTY_SUCCESS ||
        ghostty_render_state_row_cells_new(NULL, &pane->row_cells) != GHOSTTY_SUCCESS) {
        pane_terminate_and_reap(pane);
        pane_destroy(pane);
        return -1;
    }

    (void)ghostty_terminal_set(pane->terminal, GHOSTTY_TERMINAL_OPT_USERDATA, pane);
    (void)ghostty_terminal_set(pane->terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY,
                               (const void *)write_pty);
    return 0;
}

static void pane_resize(struct Pane *pane, uint16_t columns, uint16_t rows) {
    if (!pane->open || columns == 0 || rows == 0) return;
    const struct winsize size = { .ws_col = columns, .ws_row = rows };
    (void)ioctl(pane->pty_master, TIOCSWINSZ, &size);
    (void)ghostty_terminal_resize(pane->terminal, columns, rows, 0, 0);
    (void)kill(pane->child, SIGWINCH);
    pane->columns = columns;
    pane->rows = rows;
}

static void draw_separator(uint16_t x, uint16_t rows, uint8_t color) {
    // Like tmux's default pane-border behavior, only draw the shared boundary.
    // The physical terminal edges are not pane borders.
    char style[20];
    const int length = snprintf(style, sizeof(style), "\033[38;5;%um", color);
    if (length > 0) (void)write_all(STDOUT_FILENO, style, (size_t)length);
    for (uint16_t y = 0; y < rows; y++) {
        move_cursor(x, y);
        (void)write_all(STDOUT_FILENO, "│", 3);
    }
    (void)write_all(STDOUT_FILENO, "\033[0m", 4);
}

static void apply_color(GhosttyStyleColor color, bool foreground) {
    if (color.tag == GHOSTTY_STYLE_COLOR_NONE) return;

    char sequence[32];
    int length = 0;
    if (color.tag == GHOSTTY_STYLE_COLOR_PALETTE) {
        const uint8_t index = color.value.palette;
        if (index < 8) {
            length = snprintf(sequence, sizeof(sequence), "\033[%um",
                              (foreground ? 30 : 40) + index);
        } else if (index < 16) {
            length = snprintf(sequence, sizeof(sequence), "\033[%um",
                              (foreground ? 90 : 100) + (index - 8));
        } else {
            length = snprintf(sequence, sizeof(sequence), "\033[%u;5;%um",
                              foreground ? 38 : 48, index);
        }
    } else if (color.tag == GHOSTTY_STYLE_COLOR_RGB) {
        const GhosttyColorRgb rgb = color.value.rgb;
        length = snprintf(sequence, sizeof(sequence), "\033[%u;2;%u;%u;%um",
                          foreground ? 38 : 48, rgb.r, rgb.g, rgb.b);
    }
    if (length > 0) (void)write_all(STDOUT_FILENO, sequence, (size_t)length);
}

static void apply_cell_background(GhosttyCell cell) {
    GhosttyCellContentTag content_tag = GHOSTTY_CELL_CONTENT_CODEPOINT;
    (void)ghostty_cell_get(cell, GHOSTTY_CELL_DATA_CONTENT_TAG, &content_tag);
    if (content_tag == GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE) {
        GhosttyColorPaletteIndex index = 0;
        (void)ghostty_cell_get(cell, GHOSTTY_CELL_DATA_COLOR_PALETTE, &index);
        apply_color((GhosttyStyleColor){
            .tag = GHOSTTY_STYLE_COLOR_PALETTE,
            .value.palette = index,
        }, false);
    } else if (content_tag == GHOSTTY_CELL_CONTENT_BG_COLOR_RGB) {
        GhosttyColorRgb rgb = {0};
        (void)ghostty_cell_get(cell, GHOSTTY_CELL_DATA_COLOR_RGB, &rgb);
        apply_color((GhosttyStyleColor){
            .tag = GHOSTTY_STYLE_COLOR_RGB,
            .value.rgb = rgb,
        }, false);
    }
}

static void apply_style(GhosttyRenderStateRowCells cells, bool *style_active) {
    bool has_styling = false;
    (void)ghostty_render_state_row_cells_get(
        cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING, &has_styling);
    if (!has_styling) {
        if (*style_active) (void)write_all(STDOUT_FILENO, "\033[0m", 4);
        *style_active = false;
        return;
    }

    GhosttyStyle style = GHOSTTY_INIT_SIZED(GhosttyStyle);
    (void)ghostty_render_state_row_cells_get(
        cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style);
    (void)write_all(STDOUT_FILENO, "\033[0m", 4);
    *style_active = true;
    if (style.bold) (void)write_all(STDOUT_FILENO, "\033[1m", 4);
    if (style.faint) (void)write_all(STDOUT_FILENO, "\033[2m", 4);
    if (style.italic) (void)write_all(STDOUT_FILENO, "\033[3m", 4);
    if (style.underline) (void)write_all(STDOUT_FILENO, "\033[4m", 4);
    if (style.inverse) (void)write_all(STDOUT_FILENO, "\033[7m", 4);
    if (style.invisible) (void)write_all(STDOUT_FILENO, "\033[8m", 4);
    if (style.strikethrough) (void)write_all(STDOUT_FILENO, "\033[9m", 4);

    // Preserve palette identity. Resolving this through libghostty and then
    // emitting RGB would substitute libghostty's palette for the outer
    // terminal's active theme, making indexed colors differ from tmux.
    apply_color(style.fg_color, true);
    apply_color(style.bg_color, false);
}

static void write_codepoint(uint32_t codepoint) {
    char utf8[4];
    size_t length = 0;
    if (codepoint <= 0x7f) {
        utf8[0] = (char)codepoint; length = 1;
    } else if (codepoint <= 0x7ff) {
        utf8[0] = (char)(0xc0 | (codepoint >> 6));
        utf8[1] = (char)(0x80 | (codepoint & 0x3f)); length = 2;
    } else if (codepoint <= 0xffff) {
        utf8[0] = (char)(0xe0 | (codepoint >> 12));
        utf8[1] = (char)(0x80 | ((codepoint >> 6) & 0x3f));
        utf8[2] = (char)(0x80 | (codepoint & 0x3f)); length = 3;
    } else {
        utf8[0] = (char)(0xf0 | (codepoint >> 18));
        utf8[1] = (char)(0x80 | ((codepoint >> 12) & 0x3f));
        utf8[2] = (char)(0x80 | ((codepoint >> 6) & 0x3f));
        utf8[3] = (char)(0x80 | (codepoint & 0x3f)); length = 4;
    }
    (void)write_all(STDOUT_FILENO, utf8, length);
}

static void clear_pane(const struct Pane *pane) {
    // Erase-character is constrained to the pane's row, unlike CSI 2 K which
    // would erase the entire physical terminal row and damage a neighbor.
    char sequence[32];
    const int length = snprintf(sequence, sizeof(sequence), "\033[%uX", pane->columns);
    if (length <= 0) return;
    for (uint16_t y = 0; y < pane->rows; y++) {
        move_cursor(pane->x, y);
        (void)write_all(STDOUT_FILENO, sequence, (size_t)length);
    }
}

static void draw_pane_content(struct Pane *pane, bool dirty_only) {
    if (ghostty_render_state_update(pane->render_state, pane->terminal) != GHOSTTY_SUCCESS ||
        ghostty_render_state_get(pane->render_state,
                                 GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR,
                                 &pane->row_iterator) != GHOSTTY_SUCCESS) return;

    uint16_t sequential_y = 0;
    uint16_t y = 0;
    while (dirty_only
               ? ghostty_render_state_row_iterator_next_dirty(pane->row_iterator, &y)
               : ghostty_render_state_row_iterator_next(pane->row_iterator)) {
        if (!dirty_only) y = sequential_y++;
        // Paint the complete dirty row, including blanks. This is necessary
        // when an application replaces a longer line with a shorter one, but
        // avoids touching all non-dirty rows in the pane.
        move_cursor(pane->x, y);
        (void)write_all(STDOUT_FILENO, "\033[0m", 4);
        bool style_active = false;
        if (ghostty_render_state_row_get(pane->row_iterator,
                                         GHOSTTY_RENDER_STATE_ROW_DATA_CELLS,
                                         &pane->row_cells) == GHOSTTY_SUCCESS) {
            while (ghostty_render_state_row_cells_next(pane->row_cells)) {
                GhosttyCell raw_cell = 0;
                GhosttyCellWide width = GHOSTTY_CELL_WIDE_NARROW;
                (void)ghostty_render_state_row_cells_get(
                    pane->row_cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw_cell);
                (void)ghostty_cell_get(raw_cell, GHOSTTY_CELL_DATA_WIDE, &width);
                if (width == GHOSTTY_CELL_WIDE_SPACER_TAIL) continue;

                uint32_t grapheme_length = 0;
                (void)ghostty_render_state_row_cells_get(
                    pane->row_cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN,
                    &grapheme_length);

                // Render every non-tail cell, including blanks. A prompt can
                // deliberately style its trailing blanks to fill the pane
                // width; skipping them loses its background. Default blanks
                // also need to be emitted so subsequent cells retain their
                // libghostty column positions in this sequential row output.
                apply_style(pane->row_cells, &style_active);
                apply_cell_background(raw_cell);
                if (grapheme_length == 0) {
                    (void)write_all(STDOUT_FILENO, " ", 1);
                    continue;
                }

                uint32_t codepoints[16] = {0};
                (void)ghostty_render_state_row_cells_get(
                    pane->row_cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF,
                    codepoints);
                const uint32_t limit = grapheme_length < 16 ? grapheme_length : 16;
                for (uint32_t index = 0; index < limit; index++) write_codepoint(codepoints[index]);
            }
        }
        if (style_active) (void)write_all(STDOUT_FILENO, "\033[0m", 4);
    }
    (void)ghostty_render_state_clean(pane->render_state);
}

static void draw_label(const struct Pane *pane, unsigned int label, bool focused) {
    char text[8];
    const int length = snprintf(text, sizeof(text), "[%u]", label);
    if (length <= 0 || pane->columns < (uint16_t)length || pane->rows == 0) return;

    // This deliberately runs after live terminal cells and the separator. It
    // is mux-owned UI and is restored on every frame while active.
    const uint16_t x = pane->x + (pane->columns - (uint16_t)length) / 2;
    const uint16_t y = pane->rows / 2;
    move_cursor(x, y);
    (void)write_all(STDOUT_FILENO, focused ? "\033[7m" : "\033[1m", 4);
    (void)write_all(STDOUT_FILENO, text, (size_t)length);
    (void)write_all(STDOUT_FILENO, "\033[0m", 4);
}

static void begin_update(void) {
    // Synchronized updates prevent a terminal that supports DEC mode 2026
    // from presenting a half-painted pane/frame to the user.
    (void)write_all(STDOUT_FILENO, "\033[?2026h", 8);
}

static void end_update(void) {
    (void)write_all(STDOUT_FILENO, "\033[?2026l", 8);
}

static void draw_focused_cursor(const struct Pane *pane, bool hidden_by_ui) {
    bool visible = false;
    uint16_t x = 0;
    uint16_t y = 0;
    (void)ghostty_terminal_get(pane->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_VISIBLE, &visible);
    (void)ghostty_terminal_get(pane->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_X, &x);
    (void)ghostty_terminal_get(pane->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &y);
    if (hidden_by_ui || !visible || x >= pane->columns || y >= pane->rows) {
        (void)write_all(STDOUT_FILENO, "\033[?25l", 6);
        return;
    }
    move_cursor(pane->x + x, y);
    // Use a steady block until cursor-shape translation becomes part of the
    // terminal adapter. The position/visibility are application-owned.
    (void)write_all(STDOUT_FILENO, "\033[2 q\033[?25h", 11);
}

static void draw_shared_ui(const struct Pane panes[PANE_COUNT], uint16_t outer_rows,
                           unsigned int focused, bool show_labels, const struct Config *config) {
    if (panes[0].open && panes[1].open) {
        // The only shared separator touches the focused pane, so use the
        // active border style just as tmux does for an adjacent active pane.
        draw_separator(panes[1].x - 1, outer_rows, config->pane_active_border_color);
    }
    if (show_labels) {
        for (unsigned int index = 0; index < PANE_COUNT; index++) {
            if (panes[index].open) draw_label(&panes[index], index, index == focused);
        }
    }
    if (panes[focused].open) draw_focused_cursor(&panes[focused], show_labels);
}

static void render_ui(const struct Pane panes[PANE_COUNT], uint16_t outer_rows,
                      unsigned int focused, bool show_labels, const struct Config *config) {
    begin_update();
    draw_shared_ui(panes, outer_rows, focused, show_labels, config);
    end_update();
}

static void render_all(struct Pane panes[PANE_COUNT], uint16_t outer_rows,
                       unsigned int focused, bool show_labels, bool clear_outer,
                       const struct Config *config) {
    begin_update();
    if (clear_outer) (void)write_all(STDOUT_FILENO, "\033[H\033[2J", 7);
    for (unsigned int index = 0; index < PANE_COUNT; index++) {
        if (!panes[index].open) continue;
        clear_pane(&panes[index]);
        draw_pane_content(&panes[index], false);
    }
    draw_shared_ui(panes, outer_rows, focused, show_labels, config);
    end_update();
}

static void render_dirty_panes(struct Pane panes[PANE_COUNT], uint16_t outer_rows,
                               unsigned int focused, bool show_labels,
                               const bool dirty[PANE_COUNT], const struct Config *config) {
    // Drain all ready PTYs before this call. One synchronized batch amortizes
    // separator/label/cursor work across concurrent pane output and avoids
    // repainting shared UI once for every 16 KiB read.
    begin_update();
    for (unsigned int index = 0; index < PANE_COUNT; index++) {
        if (!dirty[index] || !panes[index].open) continue;
        draw_pane_content(&panes[index], true);
    }
    draw_shared_ui(panes, outer_rows, focused, show_labels, config);
    end_update();
}

static int set_raw_mode(int fd, struct termios *saved) {
    if (tcgetattr(fd, saved) == -1) return -1;
    struct termios raw = *saved;
    raw.c_iflag &= (tcflag_t) ~(BRKINT | ICRNL | INPCK | ISTRIP | IXON);
    raw.c_oflag &= (tcflag_t) ~OPOST;
    raw.c_cflag |= CS8;
    raw.c_lflag &= (tcflag_t) ~(ECHO | ICANON | IEXTEN | ISIG);
    raw.c_cc[VMIN] = 1;
    raw.c_cc[VTIME] = 0;
    return tcsetattr(fd, TCSAFLUSH, &raw);
}

static bool all_panes_closed(const struct Pane panes[PANE_COUNT]) {
    for (unsigned int index = 0; index < PANE_COUNT; index++) {
        if (panes[index].open) return false;
    }
    return true;
}

static void layout_panes(struct Pane panes[PANE_COUNT], uint16_t columns, uint16_t rows) {
    if (panes[0].open && panes[1].open) {
        // The only mux chrome is the one-column shared separator.
        const uint16_t usable = columns - 1;
        const uint16_t left_columns = usable / 2;
        panes[0].x = 0;
        panes[1].x = left_columns + 1;
        pane_resize(&panes[0], left_columns, rows);
        pane_resize(&panes[1], usable - left_columns, rows);
    } else {
        // Closing a pane is a real layout change: the surviving pane takes
        // the complete terminal viewport.
        for (unsigned int index = 0; index < PANE_COUNT; index++) {
            if (!panes[index].open) continue;
            panes[index].x = 0;
            pane_resize(&panes[index], columns, rows);
        }
    }
}

static unsigned int next_open_pane(const struct Pane panes[PANE_COUNT], unsigned int current) {
    for (unsigned int offset = 1; offset <= PANE_COUNT; offset++) {
        const unsigned int candidate = (current + offset) % PANE_COUNT;
        if (panes[candidate].open) return candidate;
    }
    return current;
}

static unsigned int pane_in_direction(const struct Pane panes[PANE_COUNT],
                                      unsigned int current, unsigned char direction) {
    // The initial layout is a fixed side-by-side split. Keep directional keys in
    // the input API now; once the layout becomes a tree this function will
    // select the geometrically nearest pane in the requested direction.
    if (direction == 'h' && current == 1 && panes[0].open) return 0;
    if (direction == 'l' && current == 0 && panes[1].open) return 1;

    // The current side-by-side layout has no pane above or below. `j` and
    // `k` intentionally do nothing until horizontal splits exist; they must
    // retain their directional, rather than cycling, semantics.
    return current;
}

static void close_pane(struct Pane *pane) {
    if (!pane->open) return;
    pane->open = false;
    pane_terminate_and_reap(pane);
    pane_destroy(pane);
}

// Reap naturally exited children independently of PTY readability. A child
// can exit while output is still buffered, or close its slave side without an
// immediately useful PTY read event; neither case should leave a dead pane.
static bool reap_exited_panes(struct Pane panes[PANE_COUNT]) {
    bool changed = false;
    for (unsigned int index = 0; index < PANE_COUNT; index++) {
        struct Pane *pane = &panes[index];
        if (!pane->open) continue;
        const pid_t result = waitpid(pane->child, NULL, WNOHANG);
        if (result == 0) continue;
        if (result == pane->child || (result == -1 && errno == ECHILD)) {
            pane->child = 0;
            pane->open = false;
            pane_destroy(pane);
            changed = true;
        }
    }
    return changed;
}

int zmux_run_pty_loop(const char *shell) {
    struct Config config;
    load_config(&config);

    struct winsize size;
    if (ioctl(STDIN_FILENO, TIOCGWINSZ, &size) == -1 ||
        size.ws_col < 3 || size.ws_row < 1) return 1;

    const uint16_t left_columns = (size.ws_col - 1) / 2;
    const uint16_t right_columns = (size.ws_col - 1) - left_columns;
    struct Pane panes[PANE_COUNT] = { { .pty_master = -1 }, { .pty_master = -1 } };
    if (pane_spawn(&panes[0], shell, left_columns, size.ws_row) == -1 ||
        pane_spawn(&panes[1], shell, right_columns, size.ws_row) == -1) {
        pane_destroy(&panes[0]);
        pane_destroy(&panes[1]);
        return 1;
    }
    panes[0].x = 0;
    panes[1].x = left_columns + 1;

    struct termios saved;
    if (set_raw_mode(STDIN_FILENO, &saved) == -1) {
        pane_destroy(&panes[0]);
        pane_destroy(&panes[1]);
        return 1;
    }

    struct sigaction old_winch;
    struct sigaction winch_action = {0};
    winch_action.sa_handler = on_winch;
    sigemptyset(&winch_action.sa_mask);
    (void)sigaction(SIGWINCH, &winch_action, &old_winch);

    struct sigaction old_sigchld;
    struct sigaction sigchld_action = {0};
    sigchld_action.sa_handler = on_sigchld;
    sigemptyset(&sigchld_action.sa_mask);
    // Deliberately omit SA_RESTART: SIGCHLD interrupts select so a naturally
    // exited pane is removed and the survivor is expanded immediately.
    (void)sigaction(SIGCHLD, &sigchld_action, &old_sigchld);

    (void)write_all(STDOUT_FILENO, "\033[?1049h\033[?25l", 14);
    unsigned int focused = 0;
    bool prefix = false;
    bool selecting_pane = false;
    uint64_t labels_until = 0;
    render_all(panes, size.ws_row, focused, false, true, &config);

    bool running = true;
    while (running && !all_panes_closed(panes)) {
        if (child_exit_pending) child_exit_pending = 0;
        if (reap_exited_panes(panes)) {
            if (all_panes_closed(panes)) break;
            if (!panes[focused].open) focused = next_open_pane(panes, focused);
            labels_until = 0;
            selecting_pane = false;
            layout_panes(panes, size.ws_col, size.ws_row);
            // A pane disappeared, so clear once to remove its old cells.
            render_all(panes, size.ws_row, focused, false, true, &config);
        }

        if (resize_pending) {
            resize_pending = 0;
            if (ioctl(STDIN_FILENO, TIOCGWINSZ, &size) == 0 &&
                size.ws_col >= 3 && size.ws_row >= 1) {
                layout_panes(panes, size.ws_col, size.ws_row);
                render_all(panes, size.ws_row, focused, selecting_pane && monotonic_milliseconds() < labels_until, true, &config);
            }
        }

        const uint64_t now = monotonic_milliseconds();
        if (selecting_pane && now >= labels_until) selecting_pane = false;
        const bool show_labels = selecting_pane && now < labels_until;
        fd_set readable;
        FD_ZERO(&readable);
        FD_SET(STDIN_FILENO, &readable);
        int highest_fd = STDIN_FILENO;
        for (unsigned int index = 0; index < PANE_COUNT; index++) {
            if (!panes[index].open || panes[index].pty_master < 0) continue;
            FD_SET(panes[index].pty_master, &readable);
            if (panes[index].pty_master > highest_fd) highest_fd = panes[index].pty_master;
        }

        struct timeval timeout;
        struct timeval *timeout_ptr = NULL;
        if (show_labels) {
            const uint64_t wait_ms = labels_until - now;
            timeout.tv_sec = (time_t)(wait_ms / 1000);
            timeout.tv_usec = (suseconds_t)((wait_ms % 1000) * 1000);
            timeout_ptr = &timeout;
        }
        const int ready = select(highest_fd + 1, &readable, NULL, NULL, timeout_ptr);
        if (ready == -1) {
            if (errno == EINTR) continue;
            break;
        }
        if (ready == 0) {
            selecting_pane = false;
            // Labels overwrite application cells. Restore their underlying
            // cells without clearing or repainting the physical terminal.
            render_all(panes, size.ws_row, focused, false, false, &config);
            continue;
        }

        if (FD_ISSET(STDIN_FILENO, &readable)) {
            char input[4096];
            const ssize_t count = read(STDIN_FILENO, input, sizeof(input));
            if (count <= 0) {
                running = false;
                continue;
            }
            for (ssize_t index = 0; index < count; index++) {
                const unsigned char byte = (unsigned char)input[index];
                if (selecting_pane) {
                    selecting_pane = false;
                    labels_until = 0;
                    if (byte >= '0' && byte < '0' + PANE_COUNT && panes[byte - '0'].open) {
                        focused = byte - '0';
                        // Restore cells hidden by labels in both panes.
                        render_all(panes, size.ws_row, focused, false, false, &config);
                    } else if (panes[focused].open) {
                        (void)write_all(panes[focused].pty_master, (const char *)&byte, 1);
                    }
                    continue;
                }
                if (prefix) {
                    prefix = false;
                    if (byte == config.prefix) (void)write_all(panes[focused].pty_master, (const char *)&byte, 1);
                    else if (byte == 'o') { focused = next_open_pane(panes, focused); render_ui(panes, size.ws_row, focused, show_labels, &config); }
                    else if (byte == 'h' || byte == 'j' || byte == 'k' || byte == 'l') {
                        focused = pane_in_direction(panes, focused, byte);
                        render_ui(panes, size.ws_row, focused, show_labels, &config);
                    }
                    else if (byte == 'q') {
                        selecting_pane = true;
                        labels_until = monotonic_milliseconds() + LABEL_TIMEOUT_MS;
                        render_ui(panes, size.ws_row, focused, true, &config);
                    }
                    else if (byte == 'x') {
                        close_pane(&panes[focused]);
                        labels_until = 0;
                        if (!all_panes_closed(panes)) focused = next_open_pane(panes, focused);
                        layout_panes(panes, size.ws_col, size.ws_row);
                        render_all(panes, size.ws_row, focused, false, true, &config);
                    }
                    else if (byte == 'd') goto shutdown;
                    else if (byte >= '0' && byte < '0' + PANE_COUNT && panes[byte - '0'].open) { focused = byte - '0'; labels_until = 0; render_ui(panes, size.ws_row, focused, false, &config); }
                    continue;
                }
                if (byte == config.prefix) { prefix = true; continue; }
                if (panes[focused].open) (void)write_all(panes[focused].pty_master, (const char *)&byte, 1);
            }
        }

        bool dirty[PANE_COUNT] = { false, false };
        for (unsigned int index = 0; index < PANE_COUNT; index++) {
            struct Pane *pane = &panes[index];
            if (!pane->open || pane->pty_master < 0 || !FD_ISSET(pane->pty_master, &readable)) continue;

            // PTYs are nonblocking. Drain the ready stream into libghostty so
            // a busy TUI results in one render batch per loop turn, not one
            // render for every read-sized chunk.
            for (;;) {
                char output[16 * 1024];
                const ssize_t count = read(pane->pty_master, output, sizeof(output));
                if (count > 0) {
                    ghostty_terminal_vt_write(pane->terminal, (const uint8_t *)output, (size_t)count);
                    dirty[index] = true;
                    continue;
                }
                if (count == 0 || (count < 0 && errno == EIO)) {
                    (void)close(pane->pty_master);
                    pane->pty_master = -1;
                }
                // EAGAIN means this PTY is drained. Other errors will be
                // resolved by the child-reaping lifecycle path above.
                break;
            }
        }
        if (dirty[0] || dirty[1]) {
            render_dirty_panes(panes, size.ws_row, focused,
                               selecting_pane && monotonic_milliseconds() < labels_until,
                               dirty, &config);
        }
    }

shutdown:
    (void)write_all(STDOUT_FILENO, "\033[?25h\033[?1049l", 14);
    (void)tcsetattr(STDIN_FILENO, TCSAFLUSH, &saved);
    (void)sigaction(SIGWINCH, &old_winch, NULL);
    (void)sigaction(SIGCHLD, &old_sigchld, NULL);
    for (unsigned int index = 0; index < PANE_COUNT; index++) {
        pane_terminate_and_reap(&panes[index]);
        pane_destroy(&panes[index]);
    }
    return 0;
}
