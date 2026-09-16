#include "pane_bridge.h"

#include <errno.h>
#include <fcntl.h>
#include <ghostty/vt.h>
#include <signal.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <util.h>
#else
#include <pty.h>
#endif

struct YamPane {
  int pty_master;
  pid_t child;
  GhosttyTerminal terminal;
};

static ssize_t write_all(int fd, const uint8_t *bytes, size_t length) {
  size_t offset = 0;
  while (offset < length) {
    const ssize_t written = write(fd, bytes + offset, length - offset);
    if (written > 0) {
      offset += (size_t)written;
      continue;
    }
    if (written < 0 && errno == EINTR)
      continue;
    if (offset != 0)
      return (ssize_t)offset;
    return -1;
  }
  return (ssize_t)offset;
}

static void terminal_write_pty(GhosttyTerminal terminal, void *userdata,
                               const uint8_t *bytes, size_t length) {
  (void)terminal;
  YamPane *pane = userdata;
  if (pane && pane->pty_master >= 0)
    (void)write_all(pane->pty_master, bytes, length);
}

static void terminate_and_reap(YamPane *pane) {
  if (!pane || pane->child <= 0)
    return;
  (void)kill(-pane->child, SIGHUP);
  (void)kill(pane->child, SIGHUP);
  (void)kill(-pane->child, SIGTERM);
  (void)kill(pane->child, SIGTERM);
  (void)kill(-pane->child, SIGKILL);
  (void)kill(pane->child, SIGKILL);
  // Never let teardown block on a wedged shell or platform PTY state. Give
  // SIGKILL a short bounded interval to become waitable; if it does not, the
  // exiting Yam process hands the already-killed child to the system reaper.
  const struct timespec pause = {.tv_sec = 0, .tv_nsec = 5000000};
  for (unsigned int attempt = 0; attempt < 20; attempt++) {
    const pid_t result = waitpid(pane->child, NULL, WNOHANG);
    if (result == pane->child || (result == -1 && errno == ECHILD))
      break;
    if (result == -1 && errno != EINTR)
      break;
    (void)nanosleep(&pause, NULL);
  }
  pane->child = 0;
}

YamPane *yam_pane_create(const char *shell, uint16_t columns, uint16_t rows) {
  if (!shell || columns == 0 || rows == 0)
    return NULL;
  YamPane *pane = calloc(1, sizeof(*pane));
  if (!pane)
    return NULL;
  pane->pty_master = -1;

  const struct winsize size = {.ws_col = columns, .ws_row = rows};
  pane->child = forkpty(&pane->pty_master, NULL, NULL, &size);
  if (pane->child == -1) {
    free(pane);
    return NULL;
  }
  if (pane->child == 0) {
    execl(shell, shell, "-i", (char *)NULL);
    _exit(127);
  }

  const int flags = fcntl(pane->pty_master, F_GETFL);
  if (flags < 0 ||
      fcntl(pane->pty_master, F_SETFL, flags | O_NONBLOCK) == -1 ||
      ghostty_terminal_new(NULL, &pane->terminal, columns, rows) !=
          GHOSTTY_SUCCESS) {
    yam_pane_destroy(pane);
    return NULL;
  }
  (void)ghostty_terminal_set(pane->terminal, GHOSTTY_TERMINAL_OPT_USERDATA,
                            pane);
  (void)ghostty_terminal_set(pane->terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY,
                            (const void *)terminal_write_pty);
  return pane;
}

void yam_pane_destroy(YamPane *pane) {
  if (!pane)
    return;
  terminate_and_reap(pane);
  if (pane->pty_master >= 0)
    (void)close(pane->pty_master);
  ghostty_terminal_free(pane->terminal);
  free(pane);
}

int yam_pane_fd(const YamPane *pane) {
  return pane ? pane->pty_master : -1;
}

pid_t yam_pane_pid(const YamPane *pane) { return pane ? pane->child : 0; }

void *yam_pane_terminal(const YamPane *pane) {
  return pane ? pane->terminal : NULL;
}

bool yam_pane_resize(YamPane *pane, uint16_t columns, uint16_t rows) {
  if (!pane || pane->pty_master < 0 || pane->child <= 0 || columns == 0 ||
      rows == 0)
    return false;
  const struct winsize size = {.ws_col = columns, .ws_row = rows};
  if (ioctl(pane->pty_master, TIOCSWINSZ, &size) == -1)
    return false;
  if (ghostty_terminal_resize(pane->terminal, columns, rows, 0, 0) !=
      GHOSTTY_SUCCESS)
    return false;
  (void)kill(pane->child, SIGWINCH);
  return true;
}

bool yam_pane_cursor(const YamPane *pane, uint16_t *x, uint16_t *y,
                     bool *visible) {
  if (!pane || !pane->terminal || !x || !y || !visible)
    return false;
  return ghostty_terminal_get(pane->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_X,
                              x) == GHOSTTY_SUCCESS &&
         ghostty_terminal_get(pane->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_Y,
                              y) == GHOSTTY_SUCCESS &&
         ghostty_terminal_get(pane->terminal,
                              GHOSTTY_TERMINAL_DATA_CURSOR_VISIBLE,
                              visible) == GHOSTTY_SUCCESS;
}

ssize_t yam_pane_write(YamPane *pane, const uint8_t *bytes, size_t length) {
  if (!pane || pane->pty_master < 0 || (!bytes && length != 0))
    return -1;
  return write_all(pane->pty_master, bytes, length);
}

ssize_t yam_pane_drain(YamPane *pane) {
  if (!pane || pane->pty_master < 0)
    return -1;
  uint8_t buffer[16384];
  const ssize_t count = read(pane->pty_master, buffer, sizeof(buffer));
  if (count > 0) {
    ghostty_terminal_vt_write(pane->terminal, buffer, (size_t)count);
    return count;
  }
  if (count < 0 && errno == EINTR)
    return yam_pane_drain(pane);
  if (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
    return -2;
  return count;
}

bool yam_pane_exited(YamPane *pane) {
  if (!pane || pane->child <= 0)
    return true;
  const pid_t result = waitpid(pane->child, NULL, WNOHANG);
  if (result == 0)
    return false;
  if (result == pane->child || (result == -1 && errno == ECHILD)) {
    pane->child = 0;
    return true;
  }
  return false;
}
