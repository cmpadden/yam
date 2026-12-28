#include "pane_bridge.h"

#include <errno.h>
#include <fcntl.h>
#include <ghostty/vt.h>
#include <ghostty/vt/modes.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <libproc.h>
#include <util.h>
#else
#include <pty.h>
#endif

#ifndef YAM_VERSION
#define YAM_VERSION "0.0.0"
#endif

// Match yam's bounded paste buffer so a malicious OSC 52 / 5522 payload cannot
// grow daemon memory unboundedly.
#define YAM_MAX_CLIPBOARD_BYTES (64 * 1024)

struct YamPane {
  int pty_master;
  int start_gate;
  pid_t child;
  GhosttyTerminal terminal;
  YamPaneReplySink reply_sink;
  void *reply_context;
  uint16_t columns;
  uint16_t rows;
  uint16_t cell_width;
  uint16_t cell_height;
  bool render_held;
  bool has_outer_scheme;
  bool outer_dark;
  bool bell_pending;
  bool notification_pending;
  YamNotification notification;
  YamProgramStatus program_status;
  YamProgressReport progress_report;
  uint64_t input_now_ms;
  bool writing_pty_output;
  bool command_running;
  uint64_t command_started_at_ms;
  bool command_completion_pending;
  YamCommandCompletion command_completion;
  bool clipboard_pending;
  uint8_t *clipboard_bytes;
  size_t clipboard_len;
};

typedef struct {
  char **values;
  char *session;
  char *pane_ref;
} YamChildEnvironment;

extern char **environ;

static void copy_bounded(char *dst, size_t dst_cap, size_t *dst_len,
                         GhosttyString src) {
  const size_t n = src.len < dst_cap ? src.len : dst_cap;
  if (n != 0 && src.ptr)
    memcpy(dst, src.ptr, n);
  *dst_len = n;
}

static void child_environment_free(YamChildEnvironment *environment) {
  if (!environment) return;
  free(environment->session);
  free(environment->pane_ref);
  free(environment->values);
  *environment = (YamChildEnvironment){0};
}

static const char session_key[] = "YAM_SESSION=";
static const char pane_key[] = "YAM_PANE=";

static char *child_env_entry(const char *key, const char *value) {
  const size_t key_len = strlen(key);
  const size_t value_size = strlen(value) + 1;
  char *entry = malloc(key_len + value_size);
  if (entry) {
    memcpy(entry, key, key_len);
    memcpy(entry + key_len, value, value_size);
  }
  return entry;
}

// Build the complete child environment before forkpty. The child can then use
// only async-signal-safe execve instead of mutating libc environment state
// between fork and exec.
static bool child_environment_create(const char *session_id, const char *pane_ref,
                                     YamChildEnvironment *result) {
  *result = (YamChildEnvironment){0};
  size_t inherited = 0;
  while (environ && environ[inherited]) inherited++;
  result->values = calloc(inherited + (session_id ? 2 : 0) + 1, sizeof(char *));
  if (!result->values) return false;

  size_t output = 0;
  for (size_t index = 0; index < inherited; index++) {
    if (strncmp(environ[index], session_key, sizeof(session_key) - 1) != 0 &&
        strncmp(environ[index], pane_key, sizeof(pane_key) - 1) != 0)
      result->values[output++] = environ[index];
  }
  if (session_id) {
    result->session = child_env_entry(session_key, session_id);
    result->pane_ref = child_env_entry(pane_key, pane_ref);
    if (!result->session || !result->pane_ref) {
      child_environment_free(result);
      return false;
    }
    result->values[output++] = result->session;
    result->values[output++] = result->pane_ref;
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

void yam_pane_set_reply_sink(YamPane *pane, YamPaneReplySink sink, void *context) {
  pane->reply_sink = sink;
  pane->reply_context = context;
}

static void terminal_write_pty(GhosttyTerminal terminal, void *userdata,
                               const uint8_t *bytes, size_t length) {
  (void)terminal;
  YamPane *pane = userdata;
  if (pane && pane->pty_master >= 0 && pane->reply_sink)
    pane->reply_sink(pane->reply_context, bytes, length);
}

static void terminal_render_hold(GhosttyTerminal terminal, void *userdata,
                                 bool held) {
  (void)terminal;
  YamPane *pane = userdata;
  if (pane)
    pane->render_held = held;
}

static void terminal_bell(GhosttyTerminal terminal, void *userdata) {
  (void)terminal;
  YamPane *pane = userdata;
  if (pane)
    pane->bell_pending = true;
}

static GhosttyString terminal_xtversion(GhosttyTerminal terminal,
                                        void *userdata) {
  (void)terminal;
  (void)userdata;
  static const char version[] = "yam " YAM_VERSION;
  return (GhosttyString){.ptr = (const uint8_t *)version,
                         .len = sizeof(version) - 1};
}

static bool terminal_size(GhosttyTerminal terminal, void *userdata,
                          GhosttySizeReportSize *out_size) {
  (void)terminal;
  const YamPane *pane = userdata;
  if (!pane || !out_size)
    return false;
  out_size->rows = pane->rows;
  out_size->columns = pane->columns;
  out_size->cell_width = pane->cell_width;
  out_size->cell_height = pane->cell_height;
  return true;
}

bool yam_pane_color_scheme(const YamPane *pane, bool *dark) {
  GhosttyColorRgb bg;
  if (ghostty_terminal_get(pane->terminal, GHOSTTY_TERMINAL_DATA_COLOR_BACKGROUND,
                           &bg) == GHOSTTY_SUCCESS) {
    // Match Ghostty's perceived-brightness threshold. Its standalone color
    // utilities are disabled in yam's libghostty build.
    *dark = 299 * bg.r + 587 * bg.g + 114 * bg.b < 127500;
    return true;
  }
  if (!pane->has_outer_scheme)
    return false;
  *dark = pane->outer_dark;
  return true;
}

void yam_pane_set_outer_scheme(YamPane *pane, bool known, bool dark) {
  pane->has_outer_scheme = known;
  pane->outer_dark = dark;
}

static bool terminal_color_scheme(GhosttyTerminal terminal, void *userdata,
                                  GhosttyColorScheme *out_scheme) {
  (void)terminal;
  bool dark;
  if (!userdata || !yam_pane_color_scheme(userdata, &dark))
    return false;
  *out_scheme = dark ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT;
  return true;
}

static bool terminal_device_attributes(GhosttyTerminal terminal, void *userdata,
                                       GhosttyDeviceAttributes *out_attrs) {
  (void)terminal;
  (void)userdata;
  if (!out_attrs)
    return false;
  out_attrs->primary.conformance_level = 62;
  out_attrs->primary.features[0] = GHOSTTY_DA_FEATURE_ANSI_COLOR;
  out_attrs->primary.features[1] = GHOSTTY_DA_FEATURE_CLIPBOARD;
  out_attrs->primary.num_features = 2;
  out_attrs->secondary.device_type = GHOSTTY_DA_DEVICE_TYPE_VT220;
  out_attrs->secondary.firmware_version = 1;
  out_attrs->secondary.rom_cartridge = 0;
  out_attrs->tertiary.unit_id = 0;
  return true;
}

static void terminal_desktop_notification(
    GhosttyTerminal terminal, void *userdata,
    const GhosttyTerminalDesktopNotification *notification) {
  (void)terminal;
  YamPane *pane = userdata;
  if (!pane || !notification)
    return;
  copy_bounded(pane->notification.title, sizeof(pane->notification.title),
               &pane->notification.title_len, notification->title);
  copy_bounded(pane->notification.body, sizeof(pane->notification.body),
               &pane->notification.body_len, notification->body);
  pane->notification_pending = true;
}

static void terminal_progress_report(
    GhosttyTerminal terminal, void *userdata,
    const GhosttyTerminalProgressReport *report) {
  (void)terminal;
  YamPane *pane = userdata;
  if (!pane || !report)
    return;
  pane->progress_report = (YamProgressReport){
      .state = (uint8_t)report->state,
      .progress = report->progress,
      .revision = pane->progress_report.revision + 1,
      .reported_at_ms = pane->input_now_ms,
  };
}

static void terminal_program_status(
    GhosttyTerminal terminal, void *userdata,
    const GhosttyTerminalProgramStatus *status) {
  (void)terminal;
  YamPane *pane = userdata;
  // This pane holds the root record only. Child reports (including clears)
  // must not replace the interactive program's status.
  if (!pane || !status || status->id.len != 0)
    return;
  if (status->state == GHOSTTY_PROGRAM_STATUS_STATE_CLEAR) {
    pane->program_status = (YamProgramStatus){0};
    return;
  }
  pane->program_status.active = true;
  pane->program_status.state = (uint8_t)status->state;
  pane->program_status.kind = (uint8_t)status->kind;
  pane->program_status.progress = status->progress;
  copy_bounded(pane->program_status.app, sizeof(pane->program_status.app),
               &pane->program_status.app_len, status->app);
  copy_bounded(pane->program_status.message,
               sizeof(pane->program_status.message),
               &pane->program_status.message_len, status->message);
}

static void clear_transient_status(YamPane *pane) {
  if (pane->program_status.state == GHOSTTY_PROGRAM_STATUS_STATE_WORKING ||
      pane->program_status.state == GHOSTTY_PROGRAM_STATUS_STATE_BLOCKED ||
      pane->program_status.state == GHOSTTY_PROGRAM_STATUS_STATE_IDLE)
    pane->program_status = (YamProgramStatus){0};
}

static void terminal_semantic_prompt(
    GhosttyTerminal terminal, void *userdata,
    const GhosttyTerminalSemanticPrompt *event) {
  (void)terminal;
  YamPane *pane = userdata;
  if (!pane || !event)
    return;
  const bool primary_prompt =
      event->kind == GHOSTTY_SEMANTIC_PROMPT_PROMPT_START &&
      event->prompt_kind == GHOSTTY_SEMANTIC_PROMPT_PROMPT_PRIMARY;
  // A new primary prompt ends transient activity and invalidates an unpaired
  // start. A normal D followed by a prompt must keep the captured completion.
  if (primary_prompt) clear_transient_status(pane);
  if (!pane->writing_pty_output) return;
  if (primary_prompt) pane->command_running = false;
  switch (event->kind) {
    case GHOSTTY_SEMANTIC_PROMPT_OUTPUT_START:
      pane->command_started_at_ms = pane->input_now_ms;
      pane->command_running = true;
      break;
    case GHOSTTY_SEMANTIC_PROMPT_COMMAND_END:
      if (!pane->command_running) break;
      pane->command_running = false;
      // Keep the first pair until consumed. Later pairs within the same
      // read have zero duration (all marks in the read share one time).
      if (pane->command_completion_pending ||
          pane->input_now_ms < pane->command_started_at_ms)
        break;
      pane->command_completion = (YamCommandCompletion){
          .duration_ms = pane->input_now_ms - pane->command_started_at_ms,
          .has_exit_code = event->has_exit_code,
          .exit_code = event->has_exit_code ? event->exit_code : 0,
      };
      pane->command_completion_pending = true;
      break;
    default:
      break;
  }
}

static void clear_command_tracking(YamPane *pane) {
  pane->command_running = false;
  pane->command_completion_pending = false;
}

static void terminal_reset(GhosttyTerminal terminal, void *userdata) {
  (void)terminal;
  YamPane *pane = userdata;
  if (pane) clear_command_tracking(pane);
}

static bool mime_is_text(GhosttyString mime) {
  if (mime.len == 0)
    return true;
  if (!mime.ptr)
    return false;
  return (mime.len >= 5 && memcmp(mime.ptr, "text/", 5) == 0);
}

static void terminal_clipboard_write(GhosttyTerminal terminal, void *userdata,
                                     const GhosttyClipboardWrite *write) {
  (void)terminal;
  YamPane *pane = userdata;
  GhosttyClipboardWriteReply reply = GHOSTTY_INIT_SIZED(GhosttyClipboardWriteReply);
  reply.result = GHOSTTY_CLIPBOARD_WRITE_RESULT_DENIED;
  if (!pane || !write) {
    if (write && write->reply)
      write->reply(write, &reply);
    return;
  }
  if (write->contents_len == 0) {
    free(pane->clipboard_bytes);
    pane->clipboard_bytes = NULL;
    pane->clipboard_len = 0;
    pane->clipboard_pending = true;
    reply.result = GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS;
    if (write->reply)
      write->reply(write, &reply);
    return;
  }
  const GhosttyClipboardContent *chosen = NULL;
  for (size_t i = 0; i < write->contents_len; i++) {
    if (mime_is_text(write->contents[i].mime)) {
      chosen = &write->contents[i];
      break;
    }
  }
  if (!chosen) {
    reply.result = GHOSTTY_CLIPBOARD_WRITE_RESULT_UNSUPPORTED;
    if (write->reply)
      write->reply(write, &reply);
    return;
  }
  if (chosen->data.len > YAM_MAX_CLIPBOARD_BYTES) {
    reply.result = GHOSTTY_CLIPBOARD_WRITE_RESULT_DENIED;
    if (write->reply)
      write->reply(write, &reply);
    return;
  }
  uint8_t *copy = NULL;
  if (chosen->data.len != 0) {
    copy = malloc(chosen->data.len);
    if (!copy) {
      reply.result = GHOSTTY_CLIPBOARD_WRITE_RESULT_IO_ERROR;
      if (write->reply)
        write->reply(write, &reply);
      return;
    }
    memcpy(copy, chosen->data.ptr, chosen->data.len);
  }
  free(pane->clipboard_bytes);
  pane->clipboard_bytes = copy;
  pane->clipboard_len = chosen->data.len;
  pane->clipboard_pending = true;
  reply.result = GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS;
  if (write->reply)
    write->reply(write, &reply);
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
                         uint16_t rows, const char *session_id,
                         const char *pane_ref, const char *const *argv) {
  if ((!shell && !argv) || columns == 0 || rows == 0 || (session_id == NULL) != (pane_ref == NULL))
    return NULL;
  YamChildEnvironment environment = {0};
  if (!child_environment_create(session_id, pane_ref, &environment))
    return NULL;
  YamPane *pane = calloc(1, sizeof(*pane));
  if (!pane) {
    child_environment_free(&environment);
    return NULL;
  }
  pane->pty_master = -1;
  pane->start_gate = -1;
  pane->columns = columns;
  pane->rows = rows;

  // A direct command must not run before the split commits. A socket pair
  // lets a vanished child fail the release without delivering SIGPIPE.
  int gate[2] = {-1, -1};
  if (argv && socketpair(AF_UNIX, SOCK_STREAM, 0, gate) == -1) {
    child_environment_free(&environment);
    free(pane);
    return NULL;
  }
  if (argv) {
    pane->start_gate = gate[0];
#ifdef SO_NOSIGPIPE
    const int enabled = 1;
    if (setsockopt(gate[0], SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled)) == -1) {
      close(gate[1]);
      child_environment_free(&environment);
      yam_pane_destroy(pane);
      return NULL;
    }
#endif
  }

  struct winsize size = {.ws_col = columns, .ws_row = rows};
  pane->child = forkpty(&pane->pty_master, NULL, NULL, &size);
  if (pane->child == -1) {
    child_environment_free(&environment);
    if (gate[1] >= 0) close(gate[1]);
    yam_pane_destroy(pane);
    return NULL;
  }
  if (pane->child == 0) {
    if (argv) {
      close(gate[0]);
      char go;
      ssize_t count;
      do { count = read(gate[1], &go, 1); } while (count == -1 && errno == EINTR);
      close(gate[1]);
      if (count != 1 || go != '1') _exit(126);
      if (working_directory && chdir(working_directory) != 0) {
        static const char message[] = "yam: could not enter the requested directory\n";
        (void)write(STDERR_FILENO, message, sizeof(message) - 1);
        _exit(126);
      }
      execve(argv[0], (char *const *)argv, environment.values);
      const int code = errno == ENOENT ? 127 : 126;
      static const char message[] = "yam: could not execute the requested program\n";
      (void)write(STDERR_FILENO, message, sizeof(message) - 1);
      _exit(code);
    }
    if (working_directory && chdir(working_directory) != 0)
      _exit(127);
    char *const interactive_arguments[] = {(char *)shell, (char *)"-i", NULL};
    char *const command_arguments[] = {(char *)shell, (char *)"-lc", (char *)command, NULL};
    execve(shell, command ? command_arguments : interactive_arguments, environment.values);
    _exit(127);
  }
  if (gate[1] >= 0) close(gate[1]);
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
  const size_t clipboard_max_bytes = YAM_MAX_CLIPBOARD_BYTES;
  const uint64_t image_storage_bytes = 0;
  const size_t image_command_bytes = 32 * 1024;
  if (ghostty_terminal_set(pane->terminal,
                           GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT,
                           &image_storage_bytes) != GHOSTTY_SUCCESS ||
      ghostty_terminal_set(pane->terminal,
                           GHOSTTY_TERMINAL_OPT_APC_MAX_BYTES_KITTY,
                           &image_command_bytes) != GHOSTTY_SUCCESS) {
    yam_pane_destroy(pane);
    return NULL;
  }
  const char *term_env = getenv("TERM");
  const char *terminfo = (term_env && term_env[0] != '\0' && strlen(term_env) <= 128)
                             ? term_env
                             : "xterm-256color";
  const GhosttyString terminfo_name = {.ptr = (const uint8_t *)terminfo,
                                       .len = strlen(terminfo)};
  (void)ghostty_terminal_set(pane->terminal,
                            GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES,
                            &scrollback_lines);
  (void)ghostty_terminal_set(pane->terminal,
                            GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES,
                            &scrollback_bytes);
  (void)ghostty_terminal_set(pane->terminal,
                            GHOSTTY_TERMINAL_OPT_CONTINUATION_MAX_BYTES,
                            &continuation_bytes);
  (void)ghostty_terminal_set(pane->terminal,
                            GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE_MAX_BYTES,
                            &clipboard_max_bytes);
  (void)ghostty_terminal_set(pane->terminal,
                            GHOSTTY_TERMINAL_OPT_TERMINFO_NAME,
                            &terminfo_name);
  (void)ghostty_terminal_set(pane->terminal, GHOSTTY_TERMINAL_OPT_USERDATA,
                            pane);
  (void)ghostty_terminal_set(pane->terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY,
                            (const void *)terminal_write_pty);
  (void)ghostty_terminal_set(pane->terminal, GHOSTTY_TERMINAL_OPT_RENDER_HOLD,
                            (const void *)terminal_render_hold);
  (void)ghostty_terminal_set(pane->terminal, GHOSTTY_TERMINAL_OPT_BELL,
                            (const void *)terminal_bell);
  (void)ghostty_terminal_set(pane->terminal, GHOSTTY_TERMINAL_OPT_XTVERSION,
                            (const void *)terminal_xtversion);
  (void)ghostty_terminal_set(pane->terminal, GHOSTTY_TERMINAL_OPT_SIZE,
                            (const void *)terminal_size);
  (void)ghostty_terminal_set(pane->terminal, GHOSTTY_TERMINAL_OPT_COLOR_SCHEME,
                            (const void *)terminal_color_scheme);
  (void)ghostty_terminal_set(pane->terminal,
                            GHOSTTY_TERMINAL_OPT_DEVICE_ATTRIBUTES,
                            (const void *)terminal_device_attributes);
  (void)ghostty_terminal_set(pane->terminal,
                            GHOSTTY_TERMINAL_OPT_DESKTOP_NOTIFICATION,
                            (const void *)terminal_desktop_notification);
  (void)ghostty_terminal_set(pane->terminal,
                            GHOSTTY_TERMINAL_OPT_PROGRESS_REPORT,
                            (const void *)terminal_progress_report);
  (void)ghostty_terminal_set(pane->terminal,
                            GHOSTTY_TERMINAL_OPT_PROGRAM_STATUS,
                            (const void *)terminal_program_status);
  (void)ghostty_terminal_set(pane->terminal,
                            GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT,
                            (const void *)terminal_semantic_prompt);
  (void)ghostty_terminal_set(pane->terminal, GHOSTTY_TERMINAL_OPT_RESET,
                            (const void *)terminal_reset);
  (void)ghostty_terminal_set(pane->terminal,
                            GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE,
                            (const void *)terminal_clipboard_write);
  return pane;
}

bool yam_pane_start(YamPane *pane, bool launch) {
  if (!pane || pane->start_gate < 0) return false;
  if (!launch) {
    close(pane->start_gate);
    pane->start_gate = -1;
    return true;
  }
  ssize_t sent;
  do {
#ifdef MSG_NOSIGNAL
    sent = send(pane->start_gate, "1", 1, MSG_NOSIGNAL);
#else
    sent = send(pane->start_gate, "1", 1, 0);
#endif
  } while (sent == -1 && errno == EINTR);
  close(pane->start_gate);
  pane->start_gate = -1;
  return sent == 1;
}

void yam_pane_close_pty(YamPane *pane) {
  if (!pane || pane->pty_master < 0) return;
  close(pane->pty_master);
  pane->pty_master = -1;
  // Remaining output may have arrived after waitpid observed the exit.
  clear_transient_status(pane);
  clear_command_tracking(pane);
}

void yam_pane_destroy(YamPane *pane) {
  if (!pane)
    return;
  if (pane->start_gate >= 0) close(pane->start_gate);
  terminate_and_reap(pane);
  if (pane->pty_master >= 0)
    (void)close(pane->pty_master);
  free(pane->clipboard_bytes);
  ghostty_terminal_free(pane->terminal);
  free(pane);
}

int yam_pane_fd(const YamPane *pane) {
  return pane ? pane->pty_master : -1;
}

pid_t yam_pane_pid(const YamPane *pane) { return pane ? pane->child : 0; }

size_t yam_pane_process_cwd(const YamPane *pane, char *buf, size_t cap) {
  if (!pane || pane->child <= 0 || cap < 2)
    return 0;
#if defined(__APPLE__)
  struct proc_vnodepathinfo info;
  if (proc_pidinfo(pane->child, PROC_PIDVNODEPATHINFO, 0, &info, sizeof(info)) !=
      sizeof(info))
    return 0;
  const char *path = info.pvi_cdir.vip_path;
  const size_t len = strnlen(path, sizeof(info.pvi_cdir.vip_path));
  if (len == 0 || len == sizeof(info.pvi_cdir.vip_path) || len >= cap || path[0] != '/')
    return 0;
  memcpy(buf, path, len);
#elif defined(__linux__)
  char link[64];
  const int link_len = snprintf(link, sizeof(link), "/proc/%ld/cwd", (long)pane->child);
  if (link_len < 0 || (size_t)link_len >= sizeof(link))
    return 0;
  const ssize_t len = readlink(link, buf, cap);
  if (len <= 0 || (size_t)len >= cap || buf[0] != '/')
    return 0;
#else
  (void)buf;
  return 0;
#endif
#if defined(__APPLE__) || defined(__linux__)
  buf[len] = '\0';
  return (size_t)len;
#endif
}

void *yam_pane_terminal(const YamPane *pane) {
  return pane ? pane->terminal : NULL;
}

bool yam_pane_render_held(const YamPane *pane) {
  return pane ? pane->render_held : false;
}

bool yam_pane_take_bell(YamPane *pane) {
  if (!pane || !pane->bell_pending)
    return false;
  pane->bell_pending = false;
  return true;
}

bool yam_pane_take_notification(YamPane *pane, YamNotification *out) {
  if (!pane || !out || !pane->notification_pending)
    return false;
  *out = pane->notification;
  pane->notification_pending = false;
  return true;
}

bool yam_pane_take_command_completion(YamPane *pane, YamCommandCompletion *out) {
  if (!pane || !out || !pane->command_completion_pending)
    return false;
  *out = pane->command_completion;
  pane->command_completion_pending = false;
  return true;
}

bool yam_pane_take_clipboard(YamPane *pane, uint8_t *out, size_t cap,
                             size_t *out_len) {
  if (!pane || !out_len || !pane->clipboard_pending)
    return false;
  if (pane->clipboard_len > cap)
    return false;
  if (pane->clipboard_len != 0 && pane->clipboard_bytes && out)
    memcpy(out, pane->clipboard_bytes, pane->clipboard_len);
  *out_len = pane->clipboard_len;
  free(pane->clipboard_bytes);
  pane->clipboard_bytes = NULL;
  pane->clipboard_len = 0;
  pane->clipboard_pending = false;
  return true;
}

void yam_pane_program_status(const YamPane *pane, YamProgramStatus *out) {
  if (!out)
    return;
  if (!pane) {
    *out = (YamProgramStatus){0};
    return;
  }
  *out = pane->program_status;
}

void yam_pane_progress_report(const YamPane *pane, YamProgressReport *out) {
  if (!out)
    return;
  if (!pane) {
    *out = (YamProgressReport){0};
    return;
  }
  *out = pane->progress_report;
}

bool yam_pane_resize(YamPane *pane, uint16_t columns, uint16_t rows,
                     uint16_t cell_width, uint16_t cell_height) {
  if (!pane || columns == 0 || rows == 0)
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
      ghostty_terminal_resize(pane->terminal, columns, rows, cell_width, cell_height);
  if (restore_wraparound) {
    wraparound.value = true;
    (void)ghostty_terminal_set(pane->terminal, GHOSTTY_TERMINAL_OPT_MODE,
                                &wraparound);
  }
  if (resize_result != GHOSTTY_SUCCESS)
    return false;
  pane->columns = columns;
  pane->rows = rows;
  const uint32_t width = (uint32_t)columns * cell_width;
  const uint32_t height = (uint32_t)rows * cell_height;
  const struct winsize size = {.ws_col = columns, .ws_row = rows,
                               .ws_xpixel = width <= UINT16_MAX ? width : 0,
                               .ws_ypixel = height <= UINT16_MAX ? height : 0};
  if (pane->pty_master >= 0 && ioctl(pane->pty_master, TIOCSWINSZ, &size) == -1)
    return false;
  if ((pane->cell_width == 0) != (cell_width == 0)) {
    const uint64_t limit = cell_width == 0 ? 0 : 1024 * 1024;
    if (ghostty_terminal_set(pane->terminal,
                             GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT,
                             &limit) != GHOSTTY_SUCCESS)
      return false;
  }
  pane->cell_width = cell_width;
  pane->cell_height = cell_height;
  // TIOCSWINSZ notifies the slave's foreground process group. Do not signal
  // the original forkpty child ourselves: it may no longer be foreground.
  return true;
}

ssize_t yam_pane_write(YamPane *pane, const uint8_t *bytes, size_t length) {
  if (!pane || pane->pty_master < 0 || (!bytes && length != 0))
    return -1;
  return yam_fd_write_nonblocking(pane->pty_master, bytes, length);
}

void yam_pane_write_output(YamPane *pane, const uint8_t *bytes, size_t length,
                           uint64_t now_ms) {
  pane->input_now_ms = now_ms;
  pane->writing_pty_output = true;
  ghostty_terminal_vt_write(pane->terminal, bytes, length);
  pane->writing_pty_output = false;
}

ssize_t yam_pane_drain(YamPane *pane, uint64_t now_ms) {
  if (!pane || pane->pty_master < 0)
    return -1;
  // Keep a single VT write bounded so a large producer cannot delay keyboard
  // handling for an entire 16 KiB parser/update operation.
  uint8_t buffer[4096];
  const ssize_t count = read(pane->pty_master, buffer, sizeof(buffer));
  if (count > 0) {
    yam_pane_write_output(pane, buffer, (size_t)count, now_ms);
    return count;
  }
  if (count < 0 && errno == EINTR)
    return yam_pane_drain(pane, now_ms);
  if (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
    return -2;
  // On Linux a closed slave is normally reported as EIO, not a zero read.
  if (count < 0 && errno == EIO) return 0;
  return count;
}

bool yam_pane_observe_exit(YamPane *pane, YamProcessExit *out) {
  if (!pane || pane->child <= 0 || !out) return false;
  siginfo_t info = {0};
  int result;
  do { result = waitid(P_PID, (id_t)pane->child, &info, WEXITED | WNOHANG | WNOWAIT); }
  while (result == -1 && errno == EINTR);
  if (result == -1) {
    if (errno != ECHILD) return false;
    pane->child = 0;
  } else if (info.si_pid == 0) return false;

  *out = (YamProcessExit){.code = -1, .signal = 0};
  if (result == 0) {
    if (info.si_code == CLD_EXITED) out->code = info.si_status;
    else if (info.si_code == CLD_KILLED || info.si_code == CLD_DUMPED)
      out->signal = info.si_status;
  }
  clear_transient_status(pane);
  return true;
}

void yam_pane_finish_observed(YamPane *pane) {
  // waitid(WNOWAIT) left the leader waitable; its PID/PGID is still ours.
  terminate_and_reap(pane);
}

bool yam_pane_reap(YamPane *pane, YamProcessExit *out) {
  if (!pane || pane->child <= 0 || !out) return false;
  int status;
  pid_t result;
  do { result = waitpid(pane->child, &status, WNOHANG); }
  while (result == -1 && errno == EINTR);
  if (result != pane->child && !(result == -1 && errno == ECHILD)) return false;
  *out = (YamProcessExit){.code = -1, .signal = 0};
  if (result == pane->child) {
    if (WIFEXITED(status)) out->code = WEXITSTATUS(status);
    else if (WIFSIGNALED(status)) out->signal = WTERMSIG(status);
  }
  pane->child = 0;
  clear_transient_status(pane);
  return true;
}
