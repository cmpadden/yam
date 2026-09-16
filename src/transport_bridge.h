#ifndef YAM_TRANSPORT_BRIDGE_H
#define YAM_TRANSPORT_BRIDGE_H

#include <stdbool.h>

/// Owner-only AF_UNIX listener/stream wrappers. Paths are filesystem sockets;
/// the listener removes its path during teardown.
typedef struct YamListener YamListener;
typedef struct YamConnection YamConnection;

YamListener *yam_listener_create(const char *path);
YamConnection *yam_listener_accept(YamListener *listener);
int yam_listener_fd(const YamListener *listener);
YamConnection *yam_connection_connect(const char *path);
int yam_connection_fd(const YamConnection *connection);
void yam_connection_destroy(YamConnection *connection);
void yam_listener_destroy(YamListener *listener);

#endif
