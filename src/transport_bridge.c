#include "transport_bridge.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stddef.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <time.h>
#if defined(__linux__)
#include <sys/random.h>
#endif
#include <unistd.h>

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
  char temporary[sizeof(((struct sockaddr_un *)0)->sun_path) + 32];
  const int name_length = snprintf(temporary, sizeof(temporary), "%s.tmp.%lu",
                                   path, (unsigned long)getpid());
  if (name_length < 0 || (size_t)name_length >= sizeof(temporary))
    return false;
  const int fd = open(temporary, O_WRONLY | O_CREAT | O_TRUNC | O_EXCL,
                      S_IRUSR | S_IWUSR);
  if (fd < 0)
    return false;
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
  const bool durable = fsync(fd) == 0;
  const bool closed = close(fd) == 0;
  if (!durable || !closed || rename(temporary, path) != 0) {
    (void)unlink(temporary);
    return false;
  }
  return chmod(path, S_IRUSR | S_IWUSR) == 0;
}

bool yam_registry_read(const char *path, char *destination,
                       unsigned long capacity) {
  if (!path || !destination || capacity < 2)
    return false;
  const int fd = open(path, O_RDONLY | O_NOFOLLOW);
  if (fd < 0)
    return false;
  struct stat metadata;
  if (fstat(fd, &metadata) != 0 || !S_ISREG(metadata.st_mode) ||
      metadata.st_uid != geteuid()) {
    (void)close(fd);
    return false;
  }
  const ssize_t count = read(fd, destination, (size_t)capacity - 1);
  const bool closed = close(fd) == 0;
  if (count <= 0 || !closed || (size_t)count == (size_t)capacity - 1)
    return false;
  destination[count] = '\0';
  return true;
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
  char fallback[64];
  if (!base || base[0] == '\0') {
    const char *tmp = getenv("TMPDIR");
    if (!tmp || tmp[0] == '\0')
      tmp = "/tmp";
    const int written = snprintf(fallback, sizeof(fallback), "%s/yam-%lu", tmp,
                                 (unsigned long)geteuid());
    if (written < 0 || (size_t)written >= sizeof(fallback))
      return false;
    base = fallback;
  } else {
    char runtime_path[sizeof(((struct sockaddr_un *)0)->sun_path)];
    const int written = snprintf(runtime_path, sizeof(runtime_path), "%s/yam", base);
    if (written < 0 || (size_t)written >= sizeof(runtime_path))
      return false;
    base = runtime_path;
    if (strlen(base) + 1 > capacity)
      return false;
    memcpy(destination, base, strlen(base) + 1);
    if (mkdir(destination, S_IRWXU) != 0 && errno != EEXIST)
      return false;
    return chmod(destination, S_IRWXU) == 0;
  }
  if (strlen(base) + 1 > capacity)
    return false;
  memcpy(destination, base, strlen(base) + 1);
  if (mkdir(destination, S_IRWXU) != 0 && errno != EEXIST)
    return false;
  return chmod(destination, S_IRWXU) == 0;
}

static int set_nonblocking(int fd) {
  const int flags = fcntl(fd, F_GETFL);
  return flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0;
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

YamListener *yam_listener_create(const char *path) {
  struct sockaddr_un address;
  socklen_t length;
  if (!address_for_path(path, &address, &length))
    return NULL;
  const int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0)
    return NULL;
  (void)unlink(path);
  if (bind(fd, (const struct sockaddr *)&address, length) != 0 ||
      chmod(path, S_IRUSR | S_IWUSR) != 0 || listen(fd, 16) != 0 ||
      !set_nonblocking(fd)) {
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
  if (fd < 0 || !set_nonblocking(fd)) {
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

YamConnection *yam_connection_connect(const char *path) {
  struct sockaddr_un address;
  socklen_t length;
  if (!address_for_path(path, &address, &length))
    return NULL;
  const int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0)
    return NULL;
  if (connect(fd, (const struct sockaddr *)&address, length) != 0 ||
      !set_nonblocking(fd)) {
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
    const ssize_t count = write(connection->fd, bytes, (size_t)length);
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
