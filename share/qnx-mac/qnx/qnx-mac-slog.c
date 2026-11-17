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
 * Usage: qnx-mac-slog [-w] [-b <set>[,<set>...]] [-N <listing>] [-P <pids>] [-e]
 *        qnx-mac-slog -l
 *   -w  live: the whole log, then each packet as it is written, until killed
 *   -b  only the buffer sets with these names
 *   -N  only the packets of buffer set files that aren't in <listing>, a file that -l wrote earlier
 *   -P  leave out the packets of the processes in <pids>, a file with a process id on each line
 *       (other lines, such as the rest of what `ls /proc` lists, are ignored)
 *   -e  entries only: leave out the packets of types 2 and 3
 *   -l  list the buffer set files in /dev/shmem/slogger2, one per line, each name in hexadecimal
 * Each option may be given once.
 * run --log runs -l before the program starts, and -N, -P and -e once it has ended: the packets of
 * the buffer sets that appeared meanwhile, of processes that weren't running when it started, and
 * nothing else, so that what it may bring back is used by those alone. Files are compared by their
 * whole names, whatever bytes those hold: slogger2 keeps a newline or a tab in a set's name, and a
 * name may end in a dot or hold "..2", so no shell could split the listing or cut the names exactly.
 * Exit status: 0, 1 when the log couldn't be read (the reason on standard error), 2 for a usage
 * error. */
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <slog2_parse.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define SLOG2_DIR "/dev/shmem/slogger2"

static int live, entries_only;

static void usage(void) {
  fputs("usage: qnx-mac-slog [-w] [-b <set>[,<set>...]] [-N <listing>] [-P <pids>] [-e]\n"
        "       qnx-mac-slog -l\n",
        stderr);
  exit(2);
}

static void fail(const char *what, const char *path) {
  fprintf(stderr, "qnx-mac-slog: %s %s: %s\n", what, path, strerror(errno));
  exit(1);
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

static int digit(int c) {
  return c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : -1;
}

/* -l: each buffer set file's name, in hexadecimal. */
static int list_files(void) {
  DIR *dir = opendir(SLOG2_DIR);
  if (!dir) fail("can't list", SLOG2_DIR);
  struct dirent *entry;
  errno = 0;
  while ((entry = readdir(dir)) != NULL) {
    if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) continue;
    char *at = hex(line, entry->d_name, strlen(entry->d_name));
    *at++ = '\n';
    fwrite(line, 1, (size_t)(at - line), stdout);
    errno = 0;
  }
  if (errno != 0) fail("can't list", SLOG2_DIR);
  closedir(dir);
  return fflush(stdout) != 0 || ferror(stdout) ? 1 : 0;
}

/* The lines of a file, in a list that grows. */
struct list {
  char **items;
  size_t count, size;
};

static void add(struct list *list, char *item) {
  if (list->count == list->size) {
    list->size = list->size ? 2 * list->size : 64;
    list->items = realloc(list->items, list->size * sizeof *list->items);
    if (!list->items) {
      fputs("qnx-mac-slog: out of memory\n", stderr);
      exit(1);
    }
  }
  list->items[list->count++] = item;
}

static void read_lines(const char *path, struct list *list) {
  FILE *f = fopen(path, "r");
  if (!f) fail("can't read", path);
  char *text = NULL;
  size_t size = 0;
  ssize_t n;
  while ((n = getline(&text, &size, f)) != -1) {
    if (n > 0 && text[n - 1] == '\n') text[--n] = '\0';
    add(list, strdup(text));
  }
  if (ferror(f)) fail("can't read", path);
  free(text);
  fclose(f);
}

/* -N: the files listed before, their names decoded from hexadecimal; a line that isn't a name in
 * hexadecimal is ignored. -P: the processes running before. */
static struct list before;
static int have_before;
static unsigned *running;
static size_t running_count;

static void read_before(const char *path) {
  struct list lines = {0};
  read_lines(path, &lines);
  for (size_t i = 0; i < lines.count; i++) {
    char *text = lines.items[i];
    size_t size = strlen(text);
    if (size == 0 || size % 2 != 0) continue;
    size_t j;
    for (j = 0; j < size / 2; j++) {
      int high = digit(text[2 * j]), low = digit(text[2 * j + 1]);
      if (high < 0 || low < 0) break;
      text[j] = (char)(high << 4 | low);
    }
    if (j < size / 2 || memchr(text, '\0', j)) continue;
    text[j] = '\0';
    add(&before, text);
  }
  have_before = 1;
}

static void read_running(const char *path) {
  struct list lines = {0};
  read_lines(path, &lines);
  running = calloc(lines.count + 1, sizeof *running);
  if (!running) {
    fputs("qnx-mac-slog: out of memory\n", stderr);
    exit(1);
  }
  for (size_t i = 0; i < lines.count; i++) {
    const char *text = lines.items[i];
    if (*text == '\0' || strspn(text, "0123456789") != strlen(text) || strlen(text) > 10) continue;
    unsigned long pid = strtoul(text, NULL, 10);
    if (pid > 0 && pid <= 0xffffffffUL) running[running_count++] = (unsigned)pid;
  }
}

static int listed_before(const char *file) {
  for (size_t i = 0; i < before.count; i++) {
    if (strcmp(before.items[i], file) == 0) return 1;
  }
  return 0;
}

static int was_running(unsigned pid) {
  for (size_t i = 0; i < running_count; i++) {
    if (running[i] == pid) return 1;
  }
  return 0;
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
  if ((entries_only && info->data_type >= 2) || (have_before && listed_before(file)) || was_running(info->owner_pid)) {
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
  char *sets = NULL, *listing = NULL, *pids = NULL;
  int option, list = 0;
  /* An option given twice is a usage error: the files are read once all the options are known, so
   * that a second -N or -P can't add to, or overrun, what the first one read. */
  while ((option = getopt(argc, argv, "wb:N:P:el")) != -1) {
    switch (option) {
      case 'w': if (live) usage(); live = 1; break;
      case 'b': if (sets) usage(); sets = optarg; break;
      case 'N': if (listing) usage(); listing = optarg; break;
      case 'P': if (pids) usage(); pids = optarg; break;
      case 'e': if (entries_only) usage(); entries_only = 1; break;
      case 'l': if (list) usage(); list = 1; break;
      default: usage();
    }
  }
  if (optind != argc || (list && (live || sets || listing || pids || entries_only))) usage();
  if (listing) read_before(listing);
  if (pids) read_running(pids);
  static char buffer[65536];
  setvbuf(stdout, buffer, _IOFBF, sizeof buffer);
  if (list) return list_files();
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
