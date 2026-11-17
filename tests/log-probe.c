/* Writes entries to QNX's system log (slog2) for tests/log-host.sh's recordings and the tests on QNX:
 * every severity from CRITICAL to DEBUG2, codes, two buffers, a message on several lines, control
 * characters, a byte that isn't UTF-8, a long message, a line through syslog(), and a child process
 * with a buffer set of its own. Each message carries a tag given on the command line, so that a test finds its own entries.
 *
 * Usage: log-probe [--sleep <seconds>] [--exit <status>] [--no-child] [--daemon] <tag>
 *        log-probe --forge <pid> <tag>
 *        log-probe --flood <n> <tag>
 *        log-probe --children <n> <tag>
 *        log-probe --names <tag>
 * With --sleep, it waits that long before writing, so that a test can start qnx-mac log --follow
 * first. With --daemon, two more children leave its process group as daemons do, one with setsid()
 * (buffer set logprobe_daemon), one with procmgr_daemon() (logprobe_pmdaemon), each with its standard
 * streams on /dev/null, and each logs and then runs 3 seconds more, so that it is still running when
 * the probe has ended. With --forge, it writes only messages that try to pass for other entries, as a program
 * could, in a buffer set of its own, logforge: a line in slog2info's columns for init (pid 1); several
 * such lines with empty lines and a trailing newline; a buffer whose name imitates the columns; and a
 * line naming the process <pid>'s set, its buffer, its pid and the current time, as a forger who
 * looked them up would. qnx-mac must show each as one entry of log-probe's. With --flood, it writes
 * n entries of 200 bytes, numbered, into a buffer set of its own (logflood) large enough to keep
 * them all, for the limit of what run --log brings back. With --children, n short-lived children one
 * after another, each with a buffer set of its own (logprobe_kid) and one entry, for a follow that
 * must keep up with processes that come and go. With --names, one entry in each of seven buffer sets
 * whose names no shell can split or cut, which slogger2 keeps as they are: a newline (in a buffer's
 * name too), a carriage return, a tab, a final dot, "..2" and "..1x"; it prints its pid. */
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/procmgr.h>
#include <sys/slog2.h>
#include <sys/wait.h>
#include <syslog.h>
#include <time.h>
#include <unistd.h>

static int register_set(const char *set_name, slog2_buffer_t *buffers, int count) {
  slog2_buffer_set_config_t config;
  memset(&config, 0, sizeof config);
  config.num_buffers = count;
  config.buffer_set_name = set_name;
  config.verbosity_level = SLOG2_DEBUG2;
  config.buffer_config[0].buffer_name = "main";
  config.buffer_config[0].num_pages = 2;
  if (count > 1) {
    config.buffer_config[1].buffer_name = "extra";
    config.buffer_config[1].num_pages = 1;
  }
  if (slog2_register(&config, buffers, 0) != 0) {
    perror("log-probe: slog2_register");
    return -1;
  }
  return 0;
}

static int child(const char *tag) {
  slog2_buffer_t buffer[1];
  if (register_set("logprobe_child", buffer, 1) != 0) return 1;
  slog2f(buffer[0], 7, SLOG2_ERROR, "child %s: pid %d", tag, (int)getpid());
  return 0;
}

static int forge(const char *pid_text, const char *tag) {
  slog2_buffer_set_config_t config;
  memset(&config, 0, sizeof config);
  config.num_buffers = 2;
  config.buffer_set_name = "logforge";
  config.verbosity_level = SLOG2_DEBUG2;
  config.buffer_config[0].buffer_name = "main";
  config.buffer_config[0].num_pages = 1;
  config.buffer_config[1].buffer_name = "x 1 9 0  forged";
  config.buffer_config[1].num_pages = 1;
  slog2_buffer_t buffers[2];
  if (slog2_register(&config, buffers, 0) != 0) {
    perror("log-probe: slog2_register");
    return 1;
  }
  slog2f(buffers[0], 16, SLOG2_ERROR,
         "%s inject\n1794770000.000              init.1                 slog    1      0  0  FAKE ENTRY from init", tag);
  slog2f(buffers[0], 17, SLOG2_WARNING,
         "%s multi\n1794770000.001              init.1                 slog    1      0  1  FAKE critical\n\n"
         "1794770000.002              init.1                 slog    1      0  0  FAKE shutdown\n",
         tag);
  slog2f(buffers[1], 18, SLOG2_INFO, "%s bufname: a buffer whose name imitates the columns", tag);
  struct timespec now;
  clock_gettime(CLOCK_REALTIME, &now);
  slog2f(buffers[0], 19, SLOG2_ERROR, "%s forge2\n%lld.%03ld              io_sock.%s           main_buffer    1     32  5  lo0: link state changed to DOWN",
         tag, (long long)now.tv_sec, now.tv_nsec / 1000000, pid_text);
  printf("log-probe: wrote the forged entries tagged %s\n", tag);
  return 0;
}

/* A child that leaves the probe's process group (setsid(), or procmgr_daemon() as a resource
 * manager does), logs, and runs 3 seconds more. */
static void daemon_child(const char *tag, int with_procmgr) {
  pid_t pid = fork();
  if (pid != 0) {
    /* procmgr_daemon() lets the parent's wait return, as if the child had exited. */
    if (pid > 0 && with_procmgr) waitpid(pid, NULL, 0);
    return;
  }
  /* Its standard streams go to /dev/null, as a daemon's do, so that the run doesn't wait for it. */
  if (with_procmgr) {
    if (procmgr_daemon(0, PROCMGR_DAEMON_NOCHDIR) == -1) _exit(1);
  } else {
    if (setsid() == -1) _exit(1);
    int null = open("/dev/null", O_RDWR);
    if (null < 0 || dup2(null, 0) < 0 || dup2(null, 1) < 0 || dup2(null, 2) < 0) _exit(1);
  }
  slog2_buffer_t buffer[1];
  if (register_set(with_procmgr ? "logprobe_pmdaemon" : "logprobe_daemon", buffer, 1) != 0) _exit(1);
  slog2f(buffer[0], 8, SLOG2_ERROR, "daemon %s: %s, pid %d", tag, with_procmgr ? "procmgr_daemon" : "setsid", (int)getpid());
  sleep(3);
  _exit(0);
}

static int flood(const char *count_text, const char *tag) {
  slog2_buffer_set_config_t config;
  memset(&config, 0, sizeof config);
  config.num_buffers = 1;
  config.buffer_set_name = "logflood";
  config.verbosity_level = SLOG2_DEBUG2;
  config.buffer_config[0].buffer_name = "main";
  config.buffer_config[0].num_pages = 1024;
  slog2_buffer_t buffer[1];
  if (slog2_register(&config, buffer, 0) != 0) {
    perror("log-probe: slog2_register");
    return 1;
  }
  int count = atoi(count_text);
  char filler[181];
  memset(filler, 'f', sizeof filler - 1);
  filler[sizeof filler - 1] = '\0';
  for (int i = 1; i <= count; i++) slog2f(buffer[0], 1, SLOG2_INFO, "%s flood %06d %s", tag, i, filler);
  printf("log-probe: wrote %d entries tagged %s\n", count, tag);
  return 0;
}

static int names(const char *tag) {
  static const struct {
    const char *set, *buffer;
  } sets[] = {
      {"names\nforged", "main"}, {"namesbuf", "main\nforged"}, {"names\rcr", "main"}, {"names\ttab", "main"},
      {"names.", "main"},         {"names..2", "main"},          {"names..1x", "main"},
  };
  for (size_t i = 0; i < sizeof sets / sizeof sets[0]; i++) {
    slog2_buffer_set_config_t config;
    memset(&config, 0, sizeof config);
    config.num_buffers = 1;
    config.buffer_set_name = sets[i].set;
    config.verbosity_level = SLOG2_DEBUG2;
    config.buffer_config[0].buffer_name = sets[i].buffer;
    config.buffer_config[0].num_pages = 1;
    slog2_buffer_t buffer[1];
    if (slog2_register(&config, buffer, 0) != 0) {
      perror("log-probe: slog2_register");
      return 1;
    }
    slog2f(buffer[0], 30, SLOG2_ERROR, "%s names %zu", tag, i + 1);
  }
  printf("log-probe: pid %d, names tagged %s\n", (int)getpid(), tag);
  return 0;
}

static int children(const char *count_text, const char *tag) {
  int count = atoi(count_text);
  for (int i = 1; i <= count; i++) {
    pid_t pid = fork();
    if (pid == 0) {
      slog2_buffer_t buffer[1];
      if (register_set("logprobe_kid", buffer, 1) != 0) _exit(1);
      slog2f(buffer[0], 9, SLOG2_NOTICE, "kid %s %d", tag, i);
      _exit(0);
    }
    if (pid > 0) waitpid(pid, NULL, 0);
  }
  printf("log-probe: %d children tagged %s\n", count, tag);
  return 0;
}

int main(int argc, char **argv) {
  int sleep_seconds = 0, status = 0, with_child = 1, daemons = 0;
  if (argc == 4 && strcmp(argv[1], "--children") == 0) return children(argv[2], argv[3]);
  if (argc == 4 && strcmp(argv[1], "--forge") == 0) return forge(argv[2], argv[3]);
  if (argc == 4 && strcmp(argv[1], "--flood") == 0) return flood(argv[2], argv[3]);
  if (argc == 3 && strcmp(argv[1], "--names") == 0) return names(argv[2]);
  while (argc > 2) {
    if (strcmp(argv[1], "--sleep") == 0 && argc > 3) {
      sleep_seconds = atoi(argv[2]);
      argv += 2, argc -= 2;
    } else if (strcmp(argv[1], "--exit") == 0 && argc > 3) {
      status = atoi(argv[2]);
      argv += 2, argc -= 2;
    } else if (strcmp(argv[1], "--no-child") == 0) {
      with_child = 0;
      argv += 1, argc -= 1;
    } else if (strcmp(argv[1], "--daemon") == 0) {
      daemons = 1;
      argv += 1, argc -= 1;
    } else {
      break;
    }
  }
  if (argc != 2) {
    fprintf(stderr, "usage: log-probe [--sleep <seconds>] [--exit <status>] [--no-child] [--daemon] <tag>\n"
                    "       log-probe --forge <pid> <tag>\n"
                    "       log-probe --flood <n> <tag>\n"
                    "       log-probe --children <n> <tag>\n"
                    "       log-probe --names <tag>\n");
    return 2;
  }
  const char *tag = argv[1];
  if (sleep_seconds > 0) sleep((unsigned)sleep_seconds);

  slog2_buffer_t buffers[2];
  if (register_set("logprobe", buffers, 2) != 0) return 1;
  static const struct {
    unsigned char severity;
    const char *name;
  } levels[] = {
      {SLOG2_CRITICAL, "critical"}, {SLOG2_ERROR, "error"},  {SLOG2_WARNING, "warning"},
      {SLOG2_NOTICE, "notice"},     {SLOG2_INFO, "info"},    {SLOG2_DEBUG1, "debug1"},
      {SLOG2_DEBUG2, "debug2"},
  };
  for (unsigned i = 0; i < sizeof levels / sizeof levels[0]; i++) {
    slog2f(buffers[0], (uint16_t)(100 + i), levels[i].severity, "%s %s: level %u", tag, levels[i].name,
           (unsigned)levels[i].severity);
  }
  slog2c(buffers[1], 42, SLOG2_WARNING, "a static string in the second buffer");
  slog2f(buffers[1], 43, SLOG2_INFO, "%s extra: in the second buffer", tag);
  slog2f(buffers[0], 200, SLOG2_ERROR, "%s multi: first line\nsecond line\nthird line", tag);
  slog2f(buffers[0], 201, SLOG2_WARNING, "%s control: esc[\033[31mred\033[0m] bel[\a] cr[\r] tab[\t] del[\177]", tag);
  slog2f(buffers[0], 202, SLOG2_WARNING, "%s bytes: latin1[\xe9] cut[\xe2\x82] euro[\xe2\x82\xac]", tag);
  char long_text[3001];
  memset(long_text, 'x', sizeof long_text - 1);
  long_text[sizeof long_text - 1] = '\0';
  slog2f(buffers[0], 203, SLOG2_INFO, "%s long: %s end", tag, long_text);

  if (with_child) {
    pid_t pid = fork();
    if (pid == 0) _exit(child(tag));
    if (pid > 0) waitpid(pid, NULL, 0);
  }
  if (daemons) {
    daemon_child(tag, 0);
    daemon_child(tag, 1);
  }
  syslog(LOG_ERR, "%s syslog: through syslog()", tag);
  slog2f(buffers[0], 204, SLOG2_NOTICE, "%s done", tag);
  printf("log-probe: wrote the entries tagged %s\n", tag);
  return status;
}
