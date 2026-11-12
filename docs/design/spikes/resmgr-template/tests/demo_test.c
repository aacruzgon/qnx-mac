// The demo device's test, run on QNX: it starts the server from its own directory on a path of its
// own (so that runs at once don't meet), then reads, writes and sends devctl commands to it as a
// client would, and stops it. It prints one "ok" or "not ok" line per check and exits with the
// number of failures.
//
//   qnx-mac run --file build/demo build/demo_test
#include <devctl.h>
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "demo.h"

static int failures;

static void check(int ok, const char *what) {
    printf("%s - %s\n", ok ? "ok" : "not ok", what);
    if (!ok) failures++;
}

static ssize_t read_all(const char *path, char *buf, size_t size) {
    int fd = open(path, O_RDONLY);
    if (fd == -1) return -1;
    ssize_t n = read(fd, buf, size - 1);
    close(fd);
    if (n >= 0) buf[n] = '\0';
    return n;
}

int main(int argc, char **argv) {
    (void)argc;
    char path[64], server[1024];
    snprintf(path, sizeof path, "/dev/demo-test-%d", getpid());
    char self[1024];
    snprintf(self, sizeof self, "%s", argv[0]);
    snprintf(server, sizeof server, "%s/demo", dirname(self));

    pid_t pid;
    char *server_argv[] = {server, "-p", path, NULL};
    extern char **environ;
    int e = posix_spawn(&pid, server, NULL, NULL, server_argv, environ);
    check(e == 0, "the server starts");
    if (e != 0) {
        fprintf(stderr, "demo_test: %s: %s\n", server, strerror(e));
        return 1;
    }
    struct stat st;
    int up = 0;
    for (int i = 0; i < 100 && !(up = stat(path, &st) == 0); i++) {
        struct timespec t = {0, 50 * 1000 * 1000};
        nanosleep(&t, NULL);
    }
    check(up, "the device appears");
    check(up && S_ISCHR(st.st_mode), "it is a character device");

    char buf[256];
    check(read_all(path, buf, sizeof buf) == 0, "a new device reads as empty");

    const char *reading = "x=1.50 y=2.25\n";
    int fd = open(path, O_WRONLY);
    check(fd != -1 && write(fd, reading, strlen(reading)) == (ssize_t)strlen(reading), "a write is taken whole");
    if (fd != -1) close(fd);
    check(read_all(path, buf, sizeof buf) == (ssize_t)strlen(reading) && strcmp(buf, reading) == 0,
          "a read returns what was written");

    struct demo_stats stats;
    fd = open(path, O_RDWR);
    e = devctl(fd, DCMD_DEMO_GET_STATS, &stats, sizeof stats, NULL);
    check(e == EOK && stats.writes == 1 && stats.reads == 1 && stats.bytes == strlen(reading), "DCMD_DEMO_GET_STATS counts");
    check(devctl(fd, DCMD_DEMO_RESET, NULL, 0, NULL) == EOK, "DCMD_DEMO_RESET");
    check(devctl(fd, __DION(_DCMD_MISC, 0x7f), NULL, 0, NULL) == ENOTTY, "an unknown command gives ENOTTY");
    close(fd);
    check(read_all(path, buf, sizeof buf) == 0, "after a reset the device is empty");

    kill(pid, SIGTERM);
    int status;
    check(waitpid(pid, &status, 0) == pid, "the server stops");
    check(stat(path, &st) == -1 && errno == ENOENT, "the device goes away with its server");
    printf("demo_test: %d failure%s\n", failures, failures == 1 ? "" : "s");
    return failures;
}
