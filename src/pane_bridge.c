#include "pane_bridge.h"

#include <errno.h>
#include <fcntl.h>
#include <ghostty/vt.h>
#include <ghostty/vt/modes.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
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
  bool render_held;
};

typedef struct {
  char **values;
  char *session;
} YamChildEnvironment;

extern char **environ;

static void child_environment_free(YamChildEnvironment *environment) {
  if (!environment) return;
  free(environment->session);
  free(environment->values);
  *environment = (YamChildEnvironment){0};
}

// Build the complete child environment before forkpty. The child can then use
// only async-signal-safe execve instead of mutating libc environment state
// between fork and exec.
static bool child_environment_create(const char *session_id,
                                     YamChildEnvironment *result) {
  if (!result) return false;
  *result = (YamChildEnvironment){0};
  size_t inherited = 0;
  while (environ && environ[inherited]) inherited++;
  result->values = calloc(inherited + (session_id ? 2 : 1), sizeof(char *));
  if (!result->values) return false;

  size_t output = 0;
  for (size_t index = 0; index < inherited; index++) {
    if (strncmp(environ[index], "YAM_SESSION=", 12) != 0)
      result->values[output++] = environ[index];
  }
  if (session_id) {
    const size_t length = strlen(session_id);
    result->session = malloc(12 + length + 1);
    if (!result->session) {
      child_environment_free(result);
      return false;
    }
    memcpy(result->session, "YAM_SESSION=", 12);
    memcpy(result->session + 12, session_id, length + 1);
    result->values[output++] = result->session;
  }
  result->values[output] = NULL;
  return true;
}

ssize_t yam_fd_write_nonblocking(int fd, const uint8_t *bytes, size_t length) {
  for (;;) {
    const ssize_t written = write(fd, bytes, length);
    if (written >= 0)
      return written;
    if (errno == EINTR)
      continue;
    if (errno == EAGAIN || errno == EWOULDBLOCK)
      return 0;
    return -1;
  }
}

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

static void terminal_render_hold(GhosttyTerminal terminal, void *userdata,
                                 bool held) {
  (void)terminal;
  YamPane *pane = userdata;
  if (pane)
    pane->render_held = held;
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
  // exiting yam process hands the already-killed child to the system reaper.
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

YamPane *yam_pane_create(const char *shell, const char *command,
                         const char *working_directory, uint16_t columns,
                         uint16_t rows, const char *session_id) {
  if (!shell || columns == 0 || rows == 0)
    return NULL;
  YamChildEnvironment environment = {0};
  if (!child_environment_create(session_id, &environment))
    return NULL;
  YamPane *pane = calloc(1, sizeof(*pane));
  if (!pane) {
    child_environment_free(&environment);
    return NULL;
  }
  pane->pty_master = -1;

  struct winsize size = {.ws_col = columns, .ws_row = rows};
  pane->child = forkpty(&pane->pty_master, NULL, NULL, &size);
  if (pane->child == -1) {
    child_environment_free(&environment);
    free(pane);
    return NULL;
  }
  if (pane->child == 0) {
    if (working_directory && chdir(working_directory) != 0)
      _exit(127);
    char *const interactive_arguments[] = {(char *)shell, (char *)"-i", NULL};
    char *const command_arguments[] = {(char *)shell, (char *)"-lc", (char *)command, NULL};
    execve(shell, command ? command_arguments : interactive_arguments, environment.values);
    _exit(127);
  }
  child_environment_free(&environment);

  const int flags = fcntl(pane->pty_master, F_GETFL);
  const int descriptor_flags = fcntl(pane->pty_master, F_GETFD);
  // Later pane processes must not keep earlier panes' PTY masters alive.
  if (flags < 0 || descriptor_flags < 0 ||
      fcntl(pane->pty_master, F_SETFL, flags | O_NONBLOCK) == -1 ||
      fcntl(pane->pty_master, F_SETFD, descriptor_flags | FD_CLOEXEC) == -1 ||
      ghostty_terminal_new(NULL, &pane->terminal, columns, rows) !=
          GHOSTTY_SUCCESS) {
    yam_pane_destroy(pane);
    return NULL;
  }
  // Keep a useful, memory- and line-bounded history by default, and retain
  // replay-safe VT continuation bytes so terminal snapshots preserve unfinished
  // escape sequences and UTF-8 clusters.
  const size_t scrollback_lines = 10000;
  const size_t scrollback_bytes = 16 * 1024 * 1024;
  const size_t continuation_bytes = 64 * 1024;
  (void)ghostty_terminal_set(pane->terminal,
                            GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES,
                            &scrollback_lines);
  (void)ghostty_terminal_set(pane->terminal,
                            GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES,
                            &scrollback_bytes);
  (void)ghostty_terminal_set(pane->terminal,
                            GHOSTTY_TERMINAL_OPT_CONTINUATION_MAX_BYTES,
                            &continuation_bytes);
  (void)ghostty_terminal_set(pane->terminal, GHOSTTY_TERMINAL_OPT_USERDATA,
                            pane);
  (void)ghostty_terminal_set(pane->terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY,
                            (const void *)terminal_write_pty);
  (void)ghostty_terminal_set(pane->terminal, GHOSTTY_TERMINAL_OPT_RENDER_HOLD,
                            (const void *)terminal_render_hold);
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

bool yam_pane_render_held(const YamPane *pane) {
  return pane ? pane->render_held : false;
}

bool yam_pane_resize(YamPane *pane, uint16_t columns, uint16_t rows) {
  if (!pane || pane->pty_master < 0 || pane->child <= 0 || columns == 0 ||
      rows == 0)
    return false;
  // libghostty normally reflows primary-screen rows on a width change. That
  // moves a shell's already rendered prompt, then SIGWINCH makes the shell
  // draw another prompt relative to the moved cursor. tmux leaves prompt
  // redraw to the shell, so yam's PTY panes need resize-without-reflow.
  //
  // libghostty does not currently expose reflow as a resize option; it derives
  // it from DEC wraparound mode. Preserve the application's original mode
  // while temporarily disabling it for this synchronous resize. This is a
  // compatibility workaround, not the desired long-term API: replace it with
  // an explicit libghostty `resize(..., .{ .reflow = false })` option when one
  // is available.
  GhosttyTerminalModeConfig wraparound = {.mode = GHOSTTY_MODE_WRAPAROUND};
  if (ghostty_terminal_get(pane->terminal, GHOSTTY_TERMINAL_DATA_MODE,
                           &wraparound) != GHOSTTY_SUCCESS)
    return false;
  const bool restore_wraparound = wraparound.value;
  if (restore_wraparound) {
    wraparound.value = false;
    if (ghostty_terminal_set(pane->terminal, GHOSTTY_TERMINAL_OPT_MODE,
                             &wraparound) != GHOSTTY_SUCCESS)
      return false;
  }
  const GhosttyResult resize_result =
      ghostty_terminal_resize(pane->terminal, columns, rows, 0, 0);
  if (restore_wraparound) {
    wraparound.value = true;
    (void)ghostty_terminal_set(pane->terminal, GHOSTTY_TERMINAL_OPT_MODE,
                                &wraparound);
  }
  if (resize_result != GHOSTTY_SUCCESS)
    return false;
  const struct winsize size = {.ws_col = columns, .ws_row = rows};
  if (ioctl(pane->pty_master, TIOCSWINSZ, &size) == -1)
    return false;
  // TIOCSWINSZ notifies the slave's foreground process group. Do not signal
  // the original forkpty child ourselves: it may no longer be foreground.
  return true;
}

ssize_t yam_pane_write(YamPane *pane, const uint8_t *bytes, size_t length) {
  if (!pane || pane->pty_master < 0 || (!bytes && length != 0))
    return -1;
  for (;;) {
    const ssize_t written = write(pane->pty_master, bytes, length);
    if (written >= 0)
      return written;
    if (errno == EINTR)
      continue;
    // A nonblocking PTY is temporarily full. The Zig runtime retains the
    // unwritten suffix and retries it when poll reports POLLOUT.
    if (errno == EAGAIN || errno == EWOULDBLOCK)
      return 0;
    return -1;
  }
}

ssize_t yam_pane_drain(YamPane *pane) {
  if (!pane || pane->pty_master < 0)
    return -1;
  // Keep a single VT write bounded so a large producer cannot delay keyboard
  // handling for an entire 16 KiB parser/update operation.
  uint8_t buffer[4096];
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
  // Exit is an edge, not state: callers turn this observation into one
  // durable pane-closed transition. Once waitpid reaps the child, reporting
  // another exit would repeat that transition on every event-loop turn.
  if (!pane || pane->child <= 0)
    return false;
  const pid_t result = waitpid(pane->child, NULL, WNOHANG);
  if (result == 0)
    return false;
  if (result == pane->child || (result == -1 && errno == ECHILD)) {
    pane->child = 0;
    return true;
  }
  return false;
}
