// `struct ucred` is a GNU Linux extension and must be enabled before every
// system header. Keep the portability choice at this C boundary rather than
// requiring callers or build systems to provide a feature-test macro.
#if defined(__linux__)
#define _GNU_SOURCE
#endif

#include "transport_bridge.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stddef.h>
#include <stdint.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <time.h>
#if defined(__linux__)
#include <sys/random.h>
#endif
#include <unistd.h>

#if defined(YAM_TESTING) || defined(YAM_CRASH_TEST)
// One-shot, thread-local faults do not affect concurrently running daemons.
static _Thread_local int state_failure = 0;
void yam_test_state_failure(int stage) { state_failure = stage; }
static bool fail_state(int stage) {
  if (state_failure != stage) return false;
  state_failure = 0;
  errno = EIO;
  return true;
}
#else
static bool fail_state(int stage) { (void)stage; return false; }
#endif

struct YamListener {
  int fd;
  char *path;
};

struct YamConnection {
  int fd;
};

bool yam_process_alive(int pid) {
  if (pid <= 0)
    return false;
  if (kill((pid_t)pid, 0) == 0)
    return true;
  // EPERM still proves a process exists, even though this caller cannot
  // signal it. All other failures (notably ESRCH) are treated as dead.
  return errno == EPERM;
}

static bool sync_parent_directory(const char *path);

static int open_private_directory(const char *path) {
  if (mkdir(path, S_IRWXU) != 0 && errno != EEXIST) return -1;
  // Validate and chmod the opened inode, never a path that can be swapped for
  // a symlink between validation and use.
  const int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
  if (fd < 0) return -1;
  struct stat value;
  if (fstat(fd, &value) == 0 && S_ISDIR(value.st_mode) &&
      value.st_uid == geteuid() && fchmod(fd, S_IRWXU) == 0) return fd;
  (void)close(fd);
  return -1;
}

static bool ensure_private_directory(const char *path) {
  const int fd = open_private_directory(path);
  if (fd < 0) return false;
  // Existing entries are synced too: an earlier failed mkdir publication may
  // have left an inode visible without persisting its parent directory entry.
  const bool synced = fsync(fd) == 0;
  const bool closed = close(fd) == 0;
  return synced && closed && sync_parent_directory(path);
}

bool yam_state_root(char *root, unsigned long root_capacity) {
  if (!root || root_capacity == 0) return false;
#if defined(YAM_TESTING)
  const char *base = ".zig-cache/yam-test-state";
  if (!ensure_private_directory(base)) return false;
  const int root_length = snprintf(root, (size_t)root_capacity, "%s/sessions", base);
#else
  const char *home = getenv("HOME");
  if (!home || home[0] == '\0') return false;
  const int root_length = snprintf(root, (size_t)root_capacity, "%s/.yam/sessions", home);
  char yam[sizeof(((struct sockaddr_un *)0)->sun_path)];
  const int yam_length = snprintf(yam, sizeof(yam), "%s/.yam", home);
  if (yam_length < 0 || (size_t)yam_length >= sizeof(yam) ||
      !ensure_private_directory(yam)) return false;
#endif
  return root_length >= 0 && (size_t)root_length < (size_t)root_capacity &&
         ensure_private_directory(root);
}

bool yam_state_paths(const char *id, char *root, unsigned long root_capacity,
                     char *session, unsigned long session_capacity,
                     char *events, unsigned long events_capacity,
                     char *checkpoint, unsigned long checkpoint_capacity) {
  if (!id || !root || !session || !events || !checkpoint ||
      strlen(id) == 0 || strchr(id, '/') || !yam_state_root(root, root_capacity))
    return false;
  const int session_length = snprintf(session, (size_t)session_capacity, "%s/%s", root, id);
  if (session_length < 0 || (size_t)session_length >= (size_t)session_capacity || !ensure_private_directory(session)) return false;
  const int events_length = snprintf(events, (size_t)events_capacity, "%s/events.log", session);
  const int checkpoint_length = snprintf(checkpoint, (size_t)checkpoint_capacity, "%s/checkpoint", session);
  return events_length >= 0 && (size_t)events_length < (size_t)events_capacity &&
         checkpoint_length >= 0 && (size_t)checkpoint_length < (size_t)checkpoint_capacity;
}

int yam_state_lock_owner(const char *path) {
  if (!path) return -1;
  const int fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR);
  if (fd < 0) return -1;
  struct stat value;
  if (fstat(fd, &value) != 0 || !S_ISREG(value.st_mode) || value.st_uid != geteuid()) { (void)close(fd); return -1; }
  if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
    const bool busy = errno == EWOULDBLOCK || errno == EAGAIN;
    (void)close(fd);
    return busy ? -2 : -1;
  }
  if (fsync(fd) != 0 || !sync_parent_directory(path)) { (void)close(fd); return -1; }
  return fd;
}

int yam_state_create_journal(const char *path) {
  if (!path) return 0;
  const int fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR);
  if (fd < 0) return errno == EEXIST ? 2 : 0;
  const bool synced = fsync(fd) == 0;
  const bool closed = close(fd) == 0;
  return synced && closed && sync_parent_directory(path);
}

int yam_state_append(const char *path, const void *bytes, unsigned long length,
                     bool strict, uint64_t max_bytes) {
  if (!path || (!bytes && length != 0)) return false;
  const int fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW,
                      S_IRUSR | S_IWUSR);
  if (fd < 0) return false;
  struct stat value;
  if (fstat(fd, &value) != 0 || !S_ISREG(value.st_mode) || value.st_uid != geteuid() || value.st_size < 0) { (void)close(fd); return 0; }
  if ((uint64_t)value.st_size > max_bytes || length > max_bytes - (uint64_t)value.st_size) { (void)close(fd); return 2; }
  const unsigned char *source = bytes;
  if (fail_state(1)) {
    if (length != 0) (void)write(fd, source, length < 7 ? (size_t)length : 7);
    (void)close(fd);
    return false;
  }
#if defined(YAM_CRASH_TEST)
  if (fail_state(7)) {
    if (length != 0) (void)write(fd, source, length < 7 ? (size_t)length : 7);
    (void)raise(SIGSTOP); // parent kills while the transaction is torn
  }
#endif
  size_t offset = 0;
  while (offset < (size_t)length) {
    const ssize_t count = write(fd, source + offset, (size_t)length - offset);
    if (count > 0) { offset += (size_t)count; continue; }
    if (count < 0 && errno == EINTR) continue;
    (void)close(fd);
    return false;
  }
  const bool ok = !strict || (!fail_state(2) && fsync(fd) == 0);
  const bool closed = close(fd) == 0;
  // Strict writes also persist the journal entry when this append created it.
  const bool committed = closed && ok && (!strict || (!fail_state(3) && sync_parent_directory(path)));
#if defined(YAM_CRASH_TEST)
  if (committed && fail_state(8)) (void)raise(SIGSTOP); // flushed, not yet published/acknowledged
#endif
  return committed;
}

bool yam_state_file_size(int fd, uint64_t *size) {
  struct stat value;
  if (!size || fstat(fd, &value) != 0 || value.st_size < 0) return false;
  *size = (uint64_t)value.st_size;
  return true;
}

int yam_state_open_recovery(const char *path) {
  if (!path) return -1;
  const int fd = open(path, O_RDWR | O_NOFOLLOW);
  if (fd < 0) return -1;
  struct stat value;
  if (fstat(fd, &value) != 0 || !S_ISREG(value.st_mode) ||
      value.st_uid != geteuid()) { (void)close(fd); return -1; }
  return fd;
}

bool yam_state_sync(const char *path) {
  const int fd = yam_state_open_recovery(path);
  if (fd < 0) return false;
  const bool synced = !fail_state(2) && fsync(fd) == 0;
  const bool closed = close(fd) == 0;
  return synced && closed && !fail_state(3) && sync_parent_directory(path);
}

bool yam_state_truncate_recovery(int fd, uint64_t length) {
  if (length > INT64_MAX) return false;
  return ftruncate(fd, (off_t)length) == 0 && fsync(fd) == 0;
}

static bool sync_parent_directory(const char *path) {
  char parent[512];
  const size_t length = strlen(path);
  if (length >= sizeof(parent)) return false;
  memcpy(parent, path, length + 1);
  char *slash = strrchr(parent, '/');
  if (!slash) strcpy(parent, ".");
  else if (slash == parent) slash[1] = '\0';
  else *slash = '\0';
  const int fd = open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
  if (fd < 0) return false;
  const bool synced = fsync(fd) == 0;
  return close(fd) == 0 && synced;
}

bool yam_state_write_checkpoint(const char *path, const void *bytes,
                                unsigned long length) {
  if (!path || (!bytes && length != 0)) return false;
  char temporary[512];
  const int temporary_length = snprintf(temporary, sizeof(temporary),
                                        "%s.tmp", path);
  if (temporary_length < 0 || (size_t)temporary_length >= sizeof(temporary))
    return false;
  // The exclusive daemon owner may safely reuse its bounded temporary path
  // after a crash. Validate the inode before truncating an orphaned candidate.
  const int fd = open(temporary, O_WRONLY | O_CREAT | O_NOFOLLOW, S_IRUSR | S_IWUSR);
  if (fd < 0) return false;
  struct stat value;
  if (fstat(fd, &value) != 0 || !S_ISREG(value.st_mode) || value.st_uid != geteuid() ||
      fchmod(fd, S_IRUSR | S_IWUSR) != 0 || ftruncate(fd, 0) != 0) { (void)close(fd); return false; }
  const unsigned char *source = bytes;
  size_t offset = 0;
  while (offset < (size_t)length) {
    const ssize_t count = write(fd, source + offset, (size_t)length - offset);
    if (count > 0) { offset += (size_t)count; continue; }
    if (count < 0 && errno == EINTR) continue;
    (void)close(fd);
    (void)unlink(temporary);
    return false;
  }
  const bool synced = fsync(fd) == 0;
  const bool closed = close(fd) == 0;
#if defined(YAM_CRASH_TEST)
  if (synced && closed && fail_state(9)) (void)raise(SIGSTOP);
#endif
  const bool ok = synced && closed && !fail_state(4) && rename(temporary, path) == 0;
#if defined(YAM_CRASH_TEST)
  if (ok && fail_state(10)) (void)raise(SIGSTOP);
#endif
  if (!ok) (void)unlink(temporary);
  // The temporary inode already has private permissions. Sync the directory
  // entry too: syncing file contents alone does not persist the replacement.
  return ok && !fail_state(5) && sync_parent_directory(path);
}

bool yam_errno_is_eintr(void) { return errno == EINTR; }
bool yam_state_missing(const char *path) {
  struct stat value;
  return path && lstat(path, &value) != 0 && errno == ENOENT;
}

int yam_state_open_readonly(const char *path) {
  if (!path) return -1;
  const int fd = open(path, O_RDONLY | O_NOFOLLOW);
  if (fd < 0) return -1;
  struct stat value;
  if (fstat(fd, &value) != 0 || !S_ISREG(value.st_mode) ||
      value.st_uid != geteuid()) {
    (void)close(fd);
    return -1;
  }
  return fd;
}

long yam_state_read_checkpoint(const char *path, void *bytes,
                               unsigned long capacity) {
  if (!path || !bytes || capacity == 0) return -1;
  const int fd = open(path, O_RDONLY | O_NOFOLLOW);
  if (fd < 0) return -1;
  struct stat value;
  if (fstat(fd, &value) != 0 || !S_ISREG(value.st_mode) ||
      value.st_uid != geteuid()) { (void)close(fd); return -1; }
  ssize_t count;
  do { count = read(fd, bytes, (size_t)capacity); } while (count < 0 && errno == EINTR);
  return close(fd) == 0 ? count : -1;
}

bool yam_state_list_checkpoints(const char *root, char *destination,
                                unsigned long capacity) {
  if (!root || !destination || capacity == 0) return false;
  DIR *directory = opendir(root);
  if (!directory) return false;
  size_t used = 0;
  bool ok = true;
  struct dirent *entry;
  while ((entry = readdir(directory))) {
    if (entry->d_name[0] == '.') continue;
    char checkpoint[512];
    const int length = snprintf(checkpoint, sizeof(checkpoint), "%s/%s/checkpoint",
                                root, entry->d_name);
    if (length < 0 || (size_t)length >= sizeof(checkpoint)) continue;
    struct stat value;
    if (stat(checkpoint, &value) != 0 || !S_ISREG(value.st_mode) ||
        value.st_uid != geteuid()) continue;
    const size_t name_length = strlen(entry->d_name);
    if (used + name_length + 1 >= (size_t)capacity) { ok = false; break; }
    memcpy(destination + used, entry->d_name, name_length);
    used += name_length;
    destination[used++] = '\n';
  }
  if (closedir(directory) != 0) ok = false;
  if (!ok) return false;
  destination[used] = '\0';
  return true;
}

bool yam_state_remove_session(const char *events_path) {
  if (!events_path) return false;
#if defined(YAM_TESTING)
  const char *prefix = ".zig-cache/yam-test-state/sessions/";
#else
  const char *home = getenv("HOME");
  if (!home || home[0] == '\0') return false;
  char prefix[512];
  const int prefix_length = snprintf(prefix, sizeof(prefix), "%s/.yam/sessions/", home);
  if (prefix_length < 0 || (size_t)prefix_length >= sizeof(prefix)) return false;
#endif
  if (strncmp(events_path, prefix, strlen(prefix)) != 0) return false;
  char session[512];
  const size_t length = strlen(events_path);
  if (length >= sizeof(session) || length < 12 || strcmp(events_path + length - 11, "/events.log") != 0) return false;
  memcpy(session, events_path, length - 11);
  session[length - 11] = '\0';
  const char *id = session + strlen(prefix);
  if (!id[0] || strchr(id, '/') || strcmp(id, ".") == 0 || strcmp(id, "..") == 0) return false;
  char checkpoint[sizeof(session) + 1];
  const int checkpoint_length = snprintf(checkpoint, sizeof(checkpoint), "%s/checkpoint", session);
  if (checkpoint_length < 0 || (size_t)checkpoint_length >= sizeof(checkpoint)) return false;
  // Remove the recovery entry point durably before deleting its journal.
  // Otherwise a crash can resurrect a checkpoint without its deletion facts.
  struct stat value;
  if (lstat(session, &value) != 0)
    return errno == ENOENT && sync_parent_directory(session);
  if (!S_ISDIR(value.st_mode) || value.st_uid != geteuid()) return false;
  if (unlink(checkpoint) != 0 && errno != ENOENT) return false;
  if (!sync_parent_directory(checkpoint)) return false;
  if (fail_state(6)) return false;
  char temporary[512];
  const int temporary_length = snprintf(temporary, sizeof(temporary), "%s.tmp", checkpoint);
  if (temporary_length < 0 || (size_t)temporary_length >= sizeof(temporary)) return false;
  if (unlink(temporary) != 0 && errno != ENOENT) return false;
  if (unlink(events_path) != 0 && errno != ENOENT) return false;
  if (!sync_parent_directory(events_path)) return false;
  char owner[512];
  const int owner_length = snprintf(owner, sizeof(owner), "%s/owner.lock", session);
  if (owner_length < 0 || (size_t)owner_length >= sizeof(owner)) return false;
  // No restore entry point or journal remains before the lock inode is removed.
  if (unlink(owner) != 0 && errno != ENOENT) return false;
  if (rmdir(session) != 0 && errno != ENOENT) return false;
  return sync_parent_directory(session);
}

bool yam_session_id_generate(char *destination, unsigned long capacity) {
  if (!destination || capacity < 37) return false;
  struct timespec now;
  if (clock_gettime(CLOCK_REALTIME, &now) != 0) return false;
  unsigned char random[16];
  if (!yam_random_bytes(random, sizeof(random))) return false;
  // UUIDv7: 48-bit Unix milliseconds, v7 nibble, RFC 4122 variant, then
  // random payload. Standard UUID text preserves the time-sortable prefix.
  const uint64_t milliseconds = (uint64_t)now.tv_sec * 1000 + (uint64_t)now.tv_nsec / 1000000;
  random[0] = (unsigned char)(milliseconds >> 40);
  random[1] = (unsigned char)(milliseconds >> 32);
  random[2] = (unsigned char)(milliseconds >> 24);
  random[3] = (unsigned char)(milliseconds >> 16);
  random[4] = (unsigned char)(milliseconds >> 8);
  random[5] = (unsigned char)milliseconds;
  random[6] = (unsigned char)((random[6] & 0x0f) | 0x70);
  random[8] = (unsigned char)((random[8] & 0x3f) | 0x80);
  const int length = snprintf(destination, (size_t)capacity,
      "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
      random[0], random[1], random[2], random[3], random[4], random[5],
      random[6], random[7], random[8], random[9], random[10], random[11],
      random[12], random[13], random[14], random[15]);
  return length == 36;
}

bool yam_random_bytes(void *destination, unsigned long length) {
  if (!destination && length != 0)
    return false;
#if defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__)
  arc4random_buf(destination, (size_t)length);
  return true;
#elif defined(__linux__)
  unsigned char *bytes = destination;
  size_t offset = 0;
  while (offset < (size_t)length) {
    const ssize_t count = getrandom(bytes + offset, (size_t)length - offset, 0);
    if (count > 0) {
      offset += (size_t)count;
      continue;
    }
    if (count < 0 && errno == EINTR)
      continue;
    return false;
  }
  return true;
#else
  const int fd = open("/dev/urandom", O_RDONLY);
  if (fd < 0)
    return false;
  unsigned char *bytes = destination;
  size_t offset = 0;
  while (offset < (size_t)length) {
    const ssize_t count = read(fd, bytes + offset, (size_t)length - offset);
    if (count > 0) {
      offset += (size_t)count;
      continue;
    }
    if (count < 0 && errno == EINTR)
      continue;
    (void)close(fd);
    return false;
  }
  (void)close(fd);
  return true;
#endif
}

bool yam_registry_publish(const char *path, const char *content) {
  if (!path)
    return false;
  if (!content)
    return unlink(path) == 0 || errno == ENOENT;
  char temporary[512];
  const int name_length = snprintf(temporary, sizeof(temporary), "%s.tmp.%lu",
                                   path, (unsigned long)getpid());
  if (name_length < 0 || (size_t)name_length >= sizeof(temporary))
    return false;
  const int fd = open(temporary, O_WRONLY | O_CREAT | O_TRUNC | O_EXCL,
                      S_IRUSR | S_IWUSR);
  if (fd < 0)
    return false;
  // Set the final mode on the new inode before any reader can see it.
  if (fchmod(fd, S_IRUSR | S_IWUSR) != 0) {
    (void)close(fd);
    (void)unlink(temporary);
    return false;
  }
  const size_t length = strlen(content);
  size_t offset = 0;
  while (offset < length) {
    const ssize_t count = write(fd, content + offset, length - offset);
    if (count > 0) {
      offset += (size_t)count;
      continue;
    }
    if (count < 0 && errno == EINTR)
      continue;
    (void)close(fd);
    (void)unlink(temporary);
    return false;
  }
  // Discovery is ephemeral: after reboot the listener is gone with the
  // daemon. Readers need atomic replacement, not a disk flush.
  if (close(fd) != 0 || rename(temporary, path) != 0) {
    (void)unlink(temporary);
    return false;
  }
  return true;
}

int yam_registry_read(const char *path, char *destination,
                       unsigned long capacity) {
  if (!path || !destination || capacity < 2)
    return -1;
  const int fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
  if (fd < 0)
    return errno == ENOENT ? 0 : -1;
  struct stat metadata;
  if (fstat(fd, &metadata) != 0 || !S_ISREG(metadata.st_mode) ||
      metadata.st_uid != geteuid()) {
    (void)close(fd);
    return -1;
  }
  const ssize_t count = read(fd, destination, (size_t)capacity - 1);
  const bool closed = close(fd) == 0;
  if (count <= 0 || !closed || (size_t)count == (size_t)capacity - 1)
    return -1;
  destination[count] = '\0';
  return 1;
}

bool yam_registry_list(const char *root, char *destination,
                       unsigned long capacity) {
  if (!root || !destination || capacity == 0)
    return false;
  DIR *directory = opendir(root);
  if (!directory)
    return false;
  size_t used = 0;
  bool ok = true;
  struct dirent *entry;
  while ((entry = readdir(directory))) {
    const char *name = entry->d_name;
    const size_t length = strlen(name);
    if (length <= 5 || strcmp(name + length - 5, ".meta") != 0)
      continue;
    struct stat metadata;
    if (fstatat(dirfd(directory), name, &metadata, AT_SYMLINK_NOFOLLOW) != 0 ||
        !S_ISREG(metadata.st_mode) || metadata.st_uid != geteuid())
      continue;
    if (used + length + 1 >= (size_t)capacity) {
      ok = false;
      break;
    }
    memcpy(destination + used, name, length);
    used += length;
    destination[used++] = '\n';
  }
  if (closedir(directory) != 0)
    ok = false;
  if (!ok)
    return false;
  destination[used] = '\0';
  return true;
}

bool yam_runtime_root(char *destination, unsigned long capacity) {
  if (!destination || capacity == 0)
    return false;
  const char *base = getenv("XDG_RUNTIME_DIR");
  int written;
  if (base && base[0] != '\0') {
    written = snprintf(destination, capacity, "%s/yam", base);
  } else {
    // TMPDIR may be scoped to a build or shell. Session discovery must use
    // the same directory in the next terminal, after that shell is gone.
    base = "/tmp";
#ifdef __APPLE__
    // Keep the usual macOS runtime location without depending on its export
    // as TMPDIR. Returned paths include a trailing slash.
    char user_temp[64];
    const size_t length = confstr(_CS_DARWIN_USER_TEMP_DIR, user_temp, sizeof(user_temp));
    if (length > 1 && length <= sizeof(user_temp)) {
      if (user_temp[length - 2] == '/') user_temp[length - 2] = '\0';
      base = user_temp;
    }
#endif
    written = snprintf(destination, capacity, "%s/yam-%lu", base,
                       (unsigned long)geteuid());
  }
  if (written < 0 || (size_t)written >= capacity) return false;
  const int fd = open_private_directory(destination);
  return fd >= 0 && close(fd) == 0;
}

static int set_nonblocking(int fd) {
  const int flags = fcntl(fd, F_GETFL);
  const int descriptor_flags = fcntl(fd, F_GETFD);
  // A pane created while attached must not retain the daemon's socket end:
  // otherwise detach closes our descriptor but the client never receives EOF.
  return flags >= 0 && descriptor_flags >= 0 &&
         fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 &&
         fcntl(fd, F_SETFD, descriptor_flags | FD_CLOEXEC) == 0;
}

static int resize_read_fd = -1;
static volatile sig_atomic_t resize_write_fd = -1;
static struct sigaction previous_winch;

static void resize_wakeup(int signal_number) {
  (void)signal_number;
  const int saved_errno = errno;
  const char byte = 0;
  // A full pipe already guarantees a wakeup. Do not do terminal I/O here.
  while (write(resize_write_fd, &byte, 1) < 0 && errno == EINTR) {}
  errno = saved_errno;
}

int yam_resize_watch_start(void) {
  if (resize_read_fd != -1)
    return -1;
  int fds[2];
  if (pipe(fds) < 0)
    return -1;
  struct sigaction action = {.sa_handler = resize_wakeup, .sa_flags = SA_RESTART};
  sigemptyset(&action.sa_mask);
  resize_write_fd = fds[1];
  if (!set_nonblocking(fds[0]) || !set_nonblocking(fds[1]) ||
      sigaction(SIGWINCH, &action, &previous_winch) < 0) {
    resize_write_fd = -1;
    close(fds[1]);
    close(fds[0]);
    return -1;
  }
  resize_read_fd = fds[0];
  return resize_read_fd;
}

void yam_resize_watch_stop(void) {
  sigaction(SIGWINCH, &previous_winch, NULL);
  close(resize_write_fd);
  resize_write_fd = -1;
  close(resize_read_fd);
  resize_read_fd = -1;
}

static int set_no_sigpipe(int fd) {
#ifdef SO_NOSIGPIPE
  const int enabled = 1;
  return setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled)) == 0;
#else
  (void)fd;
  return 1;
#endif
}

static bool address_for_path(const char *path, struct sockaddr_un *address,
                             socklen_t *length) {
  if (!path || !address || !length)
    return false;
  const size_t path_len = strlen(path);
  if (path_len == 0 || path_len >= sizeof(address->sun_path))
    return false;
  memset(address, 0, sizeof(*address));
  address->sun_family = AF_UNIX;
  memcpy(address->sun_path, path, path_len + 1);
  *length = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + path_len + 1);
  return true;
}

bool yam_socket_remove_stale(const char *path) {
  struct sockaddr_un address;
  socklen_t length;
  if (!address_for_path(path, &address, &length))
    return false;
  struct stat value;
  if (lstat(path, &value) != 0)
    return errno == ENOENT;
  if (!S_ISSOCK(value.st_mode) || value.st_uid != geteuid())
    return false;

  // A stream connect can return ECONNREFUSED when a live listener's queue
  // is full (Darwin). A datagram connect checks the bound endpoint's type
  // without entering that queue: a live stream yields EPROTOTYPE, while an
  // orphaned inode yields ECONNREFUSED. All other outcomes preserve the path.
  const int fd = socket(AF_UNIX, SOCK_DGRAM, 0);
  if (fd < 0)
    return false;
  const bool orphaned = set_nonblocking(fd) &&
      connect(fd, (const struct sockaddr *)&address, length) != 0 &&
      errno == ECONNREFUSED;
  (void)close(fd);
  if (!orphaned)
    return false;
  struct stat current;
  if (lstat(path, &current) != 0)
    return errno == ENOENT;
  if (current.st_dev != value.st_dev || current.st_ino != value.st_ino)
    return false;
  return unlink(path) == 0 || errno == ENOENT;
}

YamListener *yam_listener_create(const char *path) {
  struct sockaddr_un address;
  socklen_t length;
  if (!address_for_path(path, &address, &length))
    return NULL;
  const int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0)
    return NULL;
  // Existing socket paths are never replaced here. Stale removal requires a
  // separate liveness decision under the session owner lock.
  if (bind(fd, (const struct sockaddr *)&address, length) != 0) {
    (void)close(fd);
    return NULL;
  }
  if (chmod(path, S_IRUSR | S_IWUSR) != 0 || listen(fd, 16) != 0 ||
      !set_nonblocking(fd) || !set_no_sigpipe(fd)) {
    (void)close(fd);
    (void)unlink(path);
    return NULL;
  }
  YamListener *listener = calloc(1, sizeof(*listener));
  if (!listener) {
    (void)close(fd);
    (void)unlink(path);
    return NULL;
  }
  listener->path = strdup(path);
  if (!listener->path) {
    free(listener);
    (void)close(fd);
    (void)unlink(path);
    return NULL;
  }
  listener->fd = fd;
  return listener;
}

int yam_listener_fd(const YamListener *listener) {
  return listener ? listener->fd : -1;
}

YamConnection *yam_listener_accept(YamListener *listener) {
  if (!listener)
    return NULL;
  const int fd = accept(listener->fd, NULL, NULL);
  if (fd < 0 || !set_nonblocking(fd) || !set_no_sigpipe(fd)) {
    if (fd >= 0)
      (void)close(fd);
    return NULL;
  }
  YamConnection *connection = calloc(1, sizeof(*connection));
  if (!connection) {
    (void)close(fd);
    return NULL;
  }
  connection->fd = fd;
  return connection;
}

YamConnection *yam_connection_connect(const char *path, bool nonblocking_connect,
                                      bool *out_busy) {
  *out_busy = false;
  struct sockaddr_un address;
  socklen_t length;
  if (!address_for_path(path, &address, &length))
    return NULL;
  const int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0)
    return NULL;
  if (nonblocking_connect && !set_nonblocking(fd)) {
    (void)close(fd);
    return NULL;
  }
  if (connect(fd, (const struct sockaddr *)&address, length) != 0) {
    *out_busy = nonblocking_connect && (errno == EAGAIN || errno == EWOULDBLOCK ||
                                        errno == EINPROGRESS || errno == EINTR);
    (void)close(fd);
    return NULL;
  }
  if ((!nonblocking_connect && !set_nonblocking(fd)) || !set_no_sigpipe(fd)) {
    (void)close(fd);
    return NULL;
  }
  YamConnection *connection = calloc(1, sizeof(*connection));
  if (!connection) {
    (void)close(fd);
    return NULL;
  }
  connection->fd = fd;
  return connection;
}

int yam_connection_fd(const YamConnection *connection) {
  return connection ? connection->fd : -1;
}

bool yam_connection_is_same_user(const YamConnection *connection) {
  if (!connection || connection->fd < 0)
    return false;
#if defined(__APPLE__) || defined(__FreeBSD__)
  uid_t euid;
  gid_t egid;
  return getpeereid(connection->fd, &euid, &egid) == 0 && euid == geteuid();
#elif defined(SO_PEERCRED)
  struct ucred peer;
  socklen_t length = sizeof(peer);
  return getsockopt(connection->fd, SOL_SOCKET, SO_PEERCRED, &peer, &length) ==
             0 &&
         peer.uid == geteuid();
#else
  return false;
#endif
}

long yam_connection_read(YamConnection *connection, void *bytes,
                         unsigned long length) {
  if (!connection || (!bytes && length != 0))
    return -1;
  for (;;) {
    const ssize_t count = read(connection->fd, bytes, (size_t)length);
    if (count >= 0)
      return count;
    if (errno == EINTR)
      continue;
    if (errno == EAGAIN || errno == EWOULDBLOCK)
      return -2;
    return -1;
  }
}

long yam_connection_write(YamConnection *connection, const void *bytes,
                          unsigned long length) {
  if (!connection || (!bytes && length != 0))
    return -1;
  for (;;) {
#ifdef MSG_NOSIGNAL
    const ssize_t count = send(connection->fd, bytes, (size_t)length, MSG_NOSIGNAL);
#else
    // On Darwin the socket already has SO_NOSIGPIPE.
    const ssize_t count = send(connection->fd, bytes, (size_t)length, 0);
#endif
    if (count >= 0)
      return count;
    if (errno == EINTR)
      continue;
    if (errno == EAGAIN || errno == EWOULDBLOCK)
      return 0;
    return -1;
  }
}

void yam_connection_destroy(YamConnection *connection) {
  if (!connection)
    return;
  if (connection->fd >= 0)
    (void)close(connection->fd);
  free(connection);
}

void yam_listener_destroy(YamListener *listener) {
  if (!listener)
    return;
  if (listener->fd >= 0)
    (void)close(listener->fd);
  if (listener->path)
    (void)unlink(listener->path);
  free(listener->path);
  free(listener);
}
