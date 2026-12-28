#ifndef YAM_PANE_BRIDGE_H
#define YAM_PANE_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

typedef struct YamPane YamPane;

typedef struct {
  bool active;
  uint8_t state;
  uint8_t kind;
  int8_t progress;
  char app[64];
  size_t app_len;
  char message[128];
  size_t message_len;
} YamProgramStatus;

typedef struct {
  uint8_t state;
  int8_t progress;
  uint64_t revision;
  uint64_t reported_at_ms;
} YamProgressReport;

typedef struct {
  char title[64];
  size_t title_len;
  char body[160];
  size_t body_len;
} YamNotification;

typedef struct {
  uint64_t duration_ms;
  bool has_exit_code;
  int32_t exit_code;
} YamCommandCompletion;

/// One nonblocking write. Returns bytes written, 0 for EAGAIN/EWOULDBLOCK,
/// and -1 for a permanent error.
ssize_t yam_fd_write_nonblocking(int fd, const uint8_t *bytes, size_t length);

/// Spawn an interactive shell in a nonblocking PTY and create its libghostty
/// terminal. Starts an interactive shell when command is NULL; otherwise runs
/// command through `shell -lc` in the pane's PTY. Non-null argv instead
/// prepares a direct exec gated on yam_pane_start; destroy cancels the launch.
YamPane *yam_pane_create(const char *shell, const char *command,
                         const char *working_directory, uint16_t columns,
                         uint16_t rows, const char *session_id,
                         const char *pane_ref, const char *const *argv);
bool yam_pane_start(YamPane *pane, bool launch);
void yam_pane_close_pty(YamPane *pane);

/// Synchronous callback: the reply bytes are borrowed only during the call.
typedef void (*YamPaneReplySink)(void *context, const uint8_t *bytes, size_t length);
void yam_pane_set_reply_sink(YamPane *pane, YamPaneReplySink sink, void *context);

/// Terminate the pane's process group, reap it, and release PTY/VT resources.
void yam_pane_destroy(YamPane *pane);

int yam_pane_fd(const YamPane *pane);
pid_t yam_pane_pid(const YamPane *pane);
/// Copy the pane child's absolute cwd. Returns the length excluding the NUL,
/// or zero if the path is unavailable or does not fit.
size_t yam_pane_process_cwd(const YamPane *pane, char *buf, size_t cap);
void *yam_pane_terminal(const YamPane *pane);
bool yam_pane_color_scheme(const YamPane *pane, bool *dark);
void yam_pane_set_outer_scheme(YamPane *pane, bool known, bool dark);
bool yam_pane_render_held(const YamPane *pane);

/// Edge-triggered and latest terminal effects captured from libghostty
/// callbacks (BEL, OSC 9/777, OSC 133, OSC 9;4, OSC 7501, OSC 52/5522).
bool yam_pane_take_bell(YamPane *pane);
bool yam_pane_take_notification(YamPane *pane, YamNotification *out);
bool yam_pane_take_command_completion(YamPane *pane, YamCommandCompletion *out);
bool yam_pane_take_clipboard(YamPane *pane, uint8_t *out, size_t cap,
                             size_t *out_len);
void yam_pane_program_status(const YamPane *pane, YamProgramStatus *out);
void yam_pane_progress_report(const YamPane *pane, YamProgressReport *out);

bool yam_pane_resize(YamPane *pane, uint16_t columns, uint16_t rows,
                     uint16_t cell_width, uint16_t cell_height);

ssize_t yam_pane_write(YamPane *pane, const uint8_t *bytes, size_t length);

/// Feed live PTY bytes with their monotonic observation time. Unlike raw VT
/// writes (e.g. replay), this enables command timing from shell marks.
void yam_pane_write_output(YamPane *pane, const uint8_t *bytes, size_t length,
                           uint64_t now_ms);

/// Drain currently available PTY output into libghostty. Returns the byte
/// count, 0 for EOF, or -1 on error. EAGAIN/EWOULDBLOCK are reported as -2.
ssize_t yam_pane_drain(YamPane *pane, uint64_t now_ms);

typedef struct {
  int code;   // -1 if the process didn't exit normally or status is unavailable
  int signal; // 0 if no terminating signal was observed
} YamProcessExit;

/// Observe completion without releasing the leader PID, so its process
/// group can still be signaled while descendants hold the PTY open.
bool yam_pane_observe_exit(YamPane *pane, YamProcessExit *out);
/// End the observed leader's original group and reap the leader after PTY EOF.
void yam_pane_finish_observed(YamPane *pane);
/// Nonblocking waitpid. Reports completion at most once.
bool yam_pane_reap(YamPane *pane, YamProcessExit *out);

#endif
