/* A stand-in for libslog2parse's slog2_parse_all(), for tests/vm-tests.sh: preloaded into qnx-mac's
 * reader of the system log (LD_PRELOAD), it passes the reader packets that QNX's slogger2 can't be
 * made to hold, instead of the log's, and fails as the library may.
 *
 * LOG_SHIM=fail   one packet of a process that doesn't exist, whose name the reader looks for in
 *                 /proc (and fails to find, which sets errno), then a failure that leaves errno as
 *                 it was: the reader must not blame the library's failure on the lookup's ENOENT.
 * LOG_SHIM=filters
 *                 five packets, of processes that don't exist, for the reader's -N, -P and -e: an
 *                 entry of a set with an empty file name (pid 2147483641; -N must compare the empty
 *                 name like any other), one of "shim.1" (2147483642), one of "shim.3" (2147483643),
 *                 a type 2 packet of "shim.5" (2147483645) and a binary entry of "shim.4"
 *                 (2147483644).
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
  if (mode && strcmp(mode, "filters") == 0) {
    static const struct {
      const char *file;
      _Uint32t pid;
      int type;
    } packets[] = {{"", 2147483641, 0}, {"shim.1", 2147483642, 0}, {"shim.3", 2147483643, 0},
                   {"shim.5", 2147483645, 2}, {"shim.4", 2147483644, 1}};
    for (size_t i = 0; i < sizeof packets / sizeof packets[0]; i++) {
      memset(info->file_name, 0, sizeof info->file_name);
      strcpy(info->file_name, packets[i].file);
      info->owner_pid = packets[i].pid;
      info->data_type = packets[i].type;
      if (callback(info, text, param) != 0) return -1;
    }
    return 0;
  }
  /* A process id that no process has. */
  info->owner_pid = 2147483646;
  strcpy(info->file_name, "shim.2147483646");
  callback(info, text, param);
  return -1;
}
