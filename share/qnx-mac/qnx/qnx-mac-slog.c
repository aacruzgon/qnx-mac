/* qnx-mac-slog: prints QNX's system log (slog2) for qnx-mac log and run --log, one line per packet.
 *
 * QNX's own reader, slog2info, prints a message that has newlines as several lines of text, so that a
 * program could write a message whose second line reads as an entry of another process. This reader
 * prints every packet that slogger2 holds as exactly one line, and every field that a program
 * chooses (the buffer set's file name, the buffer's name, the message) in hexadecimal, so that
 * nothing a program writes can be taken for another entry or another field:
 *
 *   <time> <flags> <pid> <tid> <sequence> <code> <severity> <type> <file> <buffer> <process> <data>
 *
 *   time      the packet's time stamp, in nanoseconds (since the epoch, unless flags has bit 2: then
 *             since boot, which is how slogger2 -m records them)
 *   flags     the packet's flags, a number: bit 1 marks a buffer's oldest packet, bit 2 a time
 *             stamp from the monotonic clock
 *   pid       the process that owns the buffer set
 *   tid, sequence, code, severity
 *             the thread that wrote it, slogger2's sequence number, the program's code, the severity
 *             (0, shutdown, to 7, debug2)
 *   type      0 text, 1 binary, 2 a loss of synchronisation, 3 a buffer set coming online
 *   file      the buffer set's file in /dev/shmem/slogger2: <set name>.<pid>, or <set name>.<pid>..<n>
 *             for a process's further sets
 *   buffer    the buffer's name
 *   process   the base name of the process's program, if it is running when the packet is read
 *             (/proc/<pid>/exefile)
 *   data      the packet's bytes, as slogger2 holds them (a text message ends with a NUL byte)
 *
 * file, buffer, process and data are in lowercase hexadecimal, or "-" when empty or unknown.
 *
 * It reads the log through QNX's libslog2parse (its slog2_parse_all() walks every buffer set file
 * and calls back once per packet, merged in time order), and only reads. qnx-mac builds it with
 * qnx-clang and copies it into QNX: into the persistent VM once, and into a one-shot run's image. See
 * docs/design/log.md.
 *
 * Usage: qnx-mac-slog [-w] [-b <set>[,<set>...]] [-F <file>[,<file>...]]
 *   -w  live: the whole log, then each packet as it is written, until killed
 *   -b  only the buffer sets with these names
 *   -F  only the packets of these buffer set files
 * Exit status: 0, 1 when the log couldn't be read (the reason on standard error), 2 for a usage
 * error. */
#include <errno.h>
#include <fcntl.h>
#include <slog2_parse.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static int live;
/* -F's list as ",a,b,", so that a name is found as ",name,". slogger2 turns commas in names into _. */
static char *files;

static void usage(void) {
  fputs("usage: qnx-mac-slog [-w] [-b <set>[,<set>...]] [-F <file>[,<file>...]]\n", stderr);
  exit(2);
}

/* A packet's line is built here and written at once: the hexadecimal of up to 64 KB of data, of
 * the names, and the numbers. */
static char line[2 * 65536 + 2 * (2 * SLOG2_PARSE_MAX_NAME_SIZE + SLOG2_PARSE_MAX_NAME_SIZE + 256) + 256];

static char *hex(char *at, const void *data, size_t size) {
  static const char digits[] = "0123456789abcdef";
  const unsigned char *p = data;
  if (size == 0) {
    *at++ = '-';
    return at;
  }
  for (size_t i = 0; i < size; i++) {
    *at++ = digits[p[i] >> 4];
    *at++ = digits[p[i] & 15];
  }
  return at;
}

/* The base names of running processes' programs, by pid. In live mode a name is looked up again
 * after a second, since a process can exec another program. */
#define NAME_SLOTS 512
static struct {
  unsigned pid;
  int valid, known;
  time_t at;
  char name[256];
} names[NAME_SLOTS];

static const char *process_name(unsigned pid) {
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  unsigned slot = pid % NAME_SLOTS;
  if (names[slot].valid && names[slot].pid == pid && (!live || now.tv_sec - names[slot].at < 1)) {
    return names[slot].known ? names[slot].name : NULL;
  }
  names[slot].valid = 1;
  names[slot].known = 0;
  names[slot].pid = pid;
  names[slot].at = now.tv_sec;
  char path[64], text[1024];
  snprintf(path, sizeof path, "/proc/%u/exefile", pid);
  int fd = open(path, O_RDONLY);
  if (fd < 0) return NULL;
  ssize_t size = read(fd, text, sizeof text - 1);
  close(fd);
  if (size <= 0) return NULL;
  text[size] = '\0';
  text[strcspn(text, "\n")] = '\0';
  const char *base = strrchr(text, '/');
  base = base ? base + 1 : text;
  if (*base == '\0') return NULL;
  snprintf(names[slot].name, sizeof names[slot].name, "%s", base);
  names[slot].known = 1;
  return names[slot].name;
}

static int listed(const char *file) {
  size_t size = strlen(file);
  for (const char *at = strstr(files, file); at; at = strstr(at + 1, file)) {
    if (at[-1] == ',' && at[size] == ',') return 1;
  }
  return 0;
}

static int packet(slog2_packet_info_t *info, void *data, void *param) {
  (void)param;
  /* What this does here (a process's name looked up in /proc, where an exited process has none)
   * leaves errno as the library had it, so that a failure of the library's is told with its own. */
  int saved = errno;
  char file[sizeof info->file_name + 1], buffer[sizeof info->buffer_name + 1];
  memcpy(file, info->file_name, sizeof info->file_name);
  file[sizeof info->file_name] = '\0';
  memcpy(buffer, info->buffer_name, sizeof info->buffer_name);
  buffer[sizeof info->buffer_name] = '\0';
  if (files && !listed(file)) {
    errno = saved;
    return 0;
  }
  char *at = line + sprintf(line, "%llu %u %u %u %u %u %u %d ", (unsigned long long)info->timestamp,
                            (unsigned)info->flags, (unsigned)info->owner_pid, (unsigned)info->thread_id,
                            (unsigned)info->sequence_number, (unsigned)info->code, (unsigned)info->severity,
                            (int)info->data_type);
  at = hex(at, file, strlen(file));
  *at++ = ' ';
  at = hex(at, buffer, strlen(buffer));
  *at++ = ' ';
  const char *name = process_name(info->owner_pid);
  at = hex(at, name, name ? strlen(name) : 0);
  *at++ = ' ';
  at = hex(at, data, data ? info->data_size : 0);
  *at++ = '\n';
  fwrite(line, 1, (size_t)(at - line), stdout);
  if (live) fflush(stdout);
  /* Standard output gone: stop. */
  int gone = ferror(stdout);
  errno = saved;
  return gone ? 1 : 0;
}

int main(int argc, char **argv) {
  char *sets = NULL;
  int option;
  while ((option = getopt(argc, argv, "wb:F:")) != -1) {
    switch (option) {
      case 'w': live = 1; break;
      case 'b': sets = optarg; break;
      case 'F':
        files = malloc(strlen(optarg) + 3);
        if (!files) return 1;
        sprintf(files, ",%s,", optarg);
        break;
      default: usage();
    }
  }
  if (optind != argc) usage();
  static char buffer[65536];
  setvbuf(stdout, buffer, _IOFBF, sizeof buffer);
  slog2_packet_info_t info = SLOG2_PACKET_INFO_INIT;
  errno = 0;
  int result = slog2_parse_all(live ? SLOG2_PARSE_FLAGS_DYNAMIC : 0, NULL, sets, &info, packet, NULL);
  int saved = errno;
  if (fflush(stdout) != 0 || ferror(stdout)) return 1;
  if (result != 0) {
    fprintf(stderr, "qnx-mac-slog: can't read the system log: %s\n", saved ? strerror(saved) : "slog2_parse_all failed");
    return 1;
  }
  return 0;
}
