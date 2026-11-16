/* Writes entries to QNX's system log (slog2) for tests/log-host.sh's recordings and the tests on QNX:
 * every severity from CRITICAL to DEBUG2, codes, two buffers, a message on several lines, control
 * characters, a byte that isn't UTF-8, a long message, a line through syslog(), and a child process
 * with a buffer set of its own. Each message carries a tag given on the command line, so that a test finds its own entries.
 *
 * Usage: log-probe [--sleep <seconds>] [--exit <status>] [--no-child] <tag>
 *        log-probe --forge <pid> <tag>
 * With --sleep, it waits that long before writing, so that a test can start qnx-mac log --follow
 * first. With --forge, it writes only messages that try to pass for other entries, as a program
 * could, in a buffer set of its own, logforge: a line in slog2info's columns for init (pid 1); several
 * such lines with empty lines and a trailing newline; a buffer whose name imitates the columns; and a
 * line naming the process <pid>'s set, its buffer, its pid and the current time, as a forger who
 * looked them up would. qnx-mac must show each as one entry of log-probe's. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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

int main(int argc, char **argv) {
  int sleep_seconds = 0, status = 0, with_child = 1;
  if (argc == 4 && strcmp(argv[1], "--forge") == 0) return forge(argv[2], argv[3]);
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
    } else {
      break;
    }
  }
  if (argc != 2) {
    fprintf(stderr, "usage: log-probe [--sleep <seconds>] [--exit <status>] [--no-child] <tag>\n"
                    "       log-probe --forge <pid> <tag>\n");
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
  syslog(LOG_ERR, "%s syslog: through syslog()", tag);
  slog2f(buffers[0], 204, SLOG2_NOTICE, "%s done", tag);
  printf("log-probe: wrote the entries tagged %s\n", tag);
  return status;
}
