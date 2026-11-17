/* A stand-in for libslog2parse's slog2_parse_all(), for tests/vm-tests.sh: preloaded into qnx-mac's
 * reader of the system log (LD_PRELOAD), it passes the reader packets that QNX's slogger2 can't be
 * made to hold, instead of the log's, and fails as the library may.
 *
 * LOG_SHIM=fail   one packet of a process that doesn't exist, whose name the reader looks for in
 *                 /proc (and fails to find, which sets errno), then a failure that leaves errno as
 *                 it was: the reader must not blame the library's failure on the lookup's ENOENT.
 * LOG_SHIM=empty  a packet with an empty file name, then one of the file "shim.1": -N must compare
 *                 the empty name like any other.
 * Built with qnx-clang -shared. */
#include <errno.h>
#include <slog2_parse.h>
#include <stdlib.h>
#include <string.h>

int slog2_parse_all(_Uint32t flags, char *directory, char *match_list, slog2_packet_info_t *info,
                    slog2_packet_callback callback, void *param) {
  (void)flags;
  (void)directory;
  (void)match_list;
  const char *mode = getenv("LOG_SHIM");
  char text[] = "shim\0";
  info->timestamp = 1794774400000000000ULL;
  info->data_type = 0;
  info->data_size = sizeof text - 1;
  info->severity = 2;
  info->thread_id = 1;
  info->code = 7;
  memset(info->buffer_name, 0, sizeof info->buffer_name);
  strcpy(info->buffer_name, "main");
  memset(info->file_name, 0, sizeof info->file_name);
  if (mode && strcmp(mode, "empty") == 0) {
    info->owner_pid = 1;
    if (callback(info, text, param) != 0) return -1;
    strcpy(info->file_name, "shim.1");
    return callback(info, text, param) != 0 ? -1 : 0;
  }
  /* A process id that no process has. */
  info->owner_pid = 2147483646;
  strcpy(info->file_name, "shim.2147483646");
  callback(info, text, param);
  return -1;
}
