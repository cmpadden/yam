#ifndef YAM_TRANSPORT_BRIDGE_H
#define YAM_TRANSPORT_BRIDGE_H

#include <stdbool.h>
#include <stdint.h>

/// Owner-only AF_UNIX listener/stream wrappers. Paths are filesystem sockets;
/// the listener removes its path during teardown.
typedef struct YamListener YamListener;
typedef struct YamConnection YamConnection;

/// Resolve and create the owner-only daemon runtime root. Writes a
/// NUL-terminated path into `destination`; false includes insufficient space.
bool yam_runtime_root(char *destination, unsigned long capacity);

/// Fill bytes from the operating system's cryptographic random source.
bool yam_random_bytes(void *destination, unsigned long length);
/// Generates a canonical UUIDv7, whose standard text is time-sortable.
bool yam_session_id_generate(char *destination, unsigned long capacity);

/// Atomically publish an owner-only metadata record at `path`; passing NULL
/// content removes the record. The caller supplies already-serialized text.
bool yam_registry_publish(const char *path, const char *content);
/// Read a small registry record into destination and NUL terminate it.
/// Returns false for missing, oversized, partial, or unreadable records.
bool yam_registry_read(const char *path, char *destination,
                       unsigned long capacity);
/// List metadata file names beneath an owner-only runtime root as newline
/// separated entries. Returns false if the result cannot fit destination.
bool yam_registry_list(const char *root, char *destination,
                       unsigned long capacity);
/// True when PID still exists or access is denied; false only for a confirmed
/// dead/nonexistent process.
bool yam_process_alive(int pid);
/// Removes an owner-owned filesystem socket after its daemon has been proven
/// dead. Missing paths are already clean; non-sockets and foreign owners fail.
bool yam_socket_remove_stale(const char *path);

/// Creates owner-only XDG_STATE_HOME/yam/sessions/<id> paths and writes each
/// NUL-terminated result into caller-provided buffers.
bool yam_state_root(char *root, unsigned long root_capacity);
bool yam_state_paths(const char *id, char *root, unsigned long root_capacity,
                     char *session, unsigned long session_capacity,
                     char *events, unsigned long events_capacity,
                     char *checkpoint, unsigned long checkpoint_capacity);
/// Claims a new journal without replacing existing history: 1 success, 2
/// existing file, 0 uncertain failure. Restoring uses the recovery path.
int yam_state_create_journal(const char *path);
/// Exclusive lifetime owner lock: descriptor >= 0, -2 busy, -1 I/O failure.
/// Close releases the kernel lock, including on process death.
int yam_state_lock_owner(const char *path);
/// Appends a complete record to an owner-only journal, optionally fsyncing it.
/// Returns 1 on success, 2 when bounded capacity rejects before writing, 0
/// for an uncertain I/O failure. max_bytes includes existing file contents.
int yam_state_append(const char *path, const void *bytes, unsigned long length,
                     bool strict, uint64_t max_bytes);
bool yam_state_file_size(int fd, uint64_t *size);
/// Test-build-only one-shot thread-local storage fault injection.
void yam_test_state_failure(int stage);
/// Sole-writer startup recovery primitives. Schema and batch policy live in Zig.
int yam_state_open_recovery(const char *path);
bool yam_state_sync(const char *path);
bool yam_state_truncate_recovery(int fd, uint64_t length);
/// Atomically replaces a checkpoint, syncing both file and parent directory.
bool yam_state_write_checkpoint(const char *path, const void *bytes,
                                unsigned long length);
/// Reads a checkpoint, returning its byte count or -1 on failure.
long yam_state_read_checkpoint(const char *path, void *bytes,
                               unsigned long capacity);
/// Opens an owner-owned regular state file without following symlinks.
int yam_state_open_readonly(const char *path);
bool yam_errno_is_eintr(void);
bool yam_state_missing(const char *path);
/// Lists state-directory IDs that contain an owner-owned checkpoint.
bool yam_state_list_checkpoints(const char *root, char *destination,
                                unsigned long capacity);
/// Removes a session's checkpoint first, syncing it before journal deletion;
/// syncs directory removal too. Missing sessions are idempotently clean.
bool yam_state_remove_session(const char *path);

/// Single foreground client's SIGWINCH wakeup pipe. The returned descriptor
/// is nonblocking and owned by the watcher until stop restores the handler.
int yam_resize_watch_start(void);
void yam_resize_watch_stop(void);

/// Creates a listener without replacing an existing filesystem entry.
YamListener *yam_listener_create(const char *path);
YamConnection *yam_listener_accept(YamListener *listener);
int yam_listener_fd(const YamListener *listener);
// With a deadline, a full listen queue is retryable instead of blocking.
YamConnection *yam_connection_connect(const char *path, bool nonblocking_connect,
                                      bool *out_busy);
int yam_connection_fd(const YamConnection *connection);
/// Verify the AF_UNIX peer is the same effective Unix user as this process.
bool yam_connection_is_same_user(const YamConnection *connection);
/// One nonblocking operation. Read returns 0 on EOF and -2 on EAGAIN;
/// write returns 0 on EAGAIN. Both return -1 for permanent failure.
long yam_connection_read(YamConnection *connection, void *bytes,
                         unsigned long length);
long yam_connection_write(YamConnection *connection, const void *bytes,
                          unsigned long length);
void yam_connection_destroy(YamConnection *connection);
void yam_listener_destroy(YamListener *listener);

#endif
