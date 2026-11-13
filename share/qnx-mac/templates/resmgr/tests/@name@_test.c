// The test of the @name@ device, run on QNX by ctest (through qnx-mac run). It starts the server,
// which qnx-mac run installs next to it, on a path of its own (so that two runs at once, or a server
// you left running, don't meet), uses the device as a client would, and stops the server. It prints
// one "ok" or "not ok" line per check and exits with the number of failures.
//
//   qnx-mac run --file build/@name@ build/@name@_test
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

#include "@name@/@name@.h"

extern char **environ;
static int failures;

static void check(int ok, const char *what) {
    printf("%s - %s\n", ok ? "ok" : "not ok", what);
    if (!ok) failures++;
}

// Opens the device, reads what it holds into buf as a string, and closes it.
static ssize_t read_all(const char *path, char *buf, size_t size) {
    int fd = open(path, O_RDONLY);
    if (fd == -1) return -1;
    ssize_t n = read(fd, buf, size - 1);
    close(fd);
    if (n >= 0) buf[n] = '\0';
    return n;
}

static void sleep_ms(long ms) {
    struct timespec t = {ms / 1000, (ms % 1000) * 1000000L};
    nanosleep(&t, NULL);
}

// Starts a second server on the same path: it must refuse it and exit 1 at once. Killed if it
// doesn't, so that the test goes on.
static int second_server_refused(char *const argv[]) {
    pid_t pid;
    if (posix_spawn(&pid, argv[0], NULL, NULL, argv, environ) != 0) return 0;
    int status = 0;
    for (int i = 0; i < 60; i++) {
        if (waitpid(pid, &status, WNOHANG) == pid) return WIFEXITED(status) && WEXITSTATUS(status) == 1;
        sleep_ms(50);
    }
    kill(pid, SIGTERM);
    waitpid(pid, &status, 0);
    return 0;
}

int main(int argc, char **argv) {
    (void)argc;
    char path[64], self[1024], server[1100];
    snprintf(path, sizeof path, "/dev/@name@-test-%d", (int)getpid());
    snprintf(self, sizeof self, "%s", argv[0]);
    snprintf(server, sizeof server, "%s/@name@", dirname(self));

    pid_t pid;
    char *server_argv[] = {server, "-p", path, NULL};
    int e = posix_spawn(&pid, server, NULL, NULL, server_argv, environ);
    check(e == 0, "the server starts");
    if (e != 0) {
        fprintf(stderr, "@name@_test: %s: %s\n", server, strerror(e));
        return 1;
    }
    // The path appears once the server has attached it.
    struct stat st;
    int up = 0;
    for (int i = 0; i < 100 && !(up = stat(path, &st) == 0); i++) sleep_ms(50);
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
    check(stat(path, &st) == 0 && st.st_size == (off_t)strlen(reading), "stat() shows the size");
    check(second_server_refused(server_argv), "a second server refuses the path, which exists");
    check(read_all(path, buf, sizeof buf) == (ssize_t)strlen(reading) && strcmp(buf, reading) == 0,
          "the first server still has the path");

    // Each open() has its own offset: a second reader starts from the beginning.
    int a = open(path, O_RDONLY), b = open(path, O_RDONLY);
    char first[8], second[8];
    int independent = a != -1 && b != -1 && read(a, first, 4) == 4 && read(b, second, 4) == 4 &&
                      memcmp(first, second, 4) == 0 && read(a, first, 4) == 4 && memcmp(first, reading + 4, 4) == 0;
    check(independent, "two readers have offsets of their own");
    if (a != -1) close(a);
    if (b != -1) close(b);

    static char big[@NAME_C@_CAPACITY + 1];
    memset(big, 'x', sizeof big);
    fd = open(path, O_WRONLY);
    errno = 0;
    check(fd != -1 && write(fd, big, sizeof big) == -1 && errno == EFBIG, "a write longer than the device gives EFBIG");
    if (fd != -1) close(fd);
    // A write of exactly the capacity fits; then the reading is put back.
    fd = open(path, O_WRONLY);
    check(fd != -1 && write(fd, big, @NAME_C@_CAPACITY) == @NAME_C@_CAPACITY, "a write of exactly the capacity fits");
    check(fd != -1 && write(fd, reading, strlen(reading)) == (ssize_t)strlen(reading), "a write replaces it again");
    if (fd != -1) close(fd);
    // The server checks that the client opened the device for writing.
    fd = open(path, O_RDONLY);
    errno = 0;
    check(fd != -1 && write(fd, "x", 1) == -1 && errno == EBADF, "a write to a device opened read-only gives EBADF");
    if (fd != -1) close(fd);

    struct @name_c@_stats stats;
    fd = open(path, O_RDWR);
    e = devctl(fd, DCMD_@NAME_C@_GET_STATS, &stats, sizeof stats, NULL);
    check(e == EOK && stats.writes == 3 && stats.reads == 5 && stats.bytes == strlen(reading),
          "DCMD_@NAME_C@_GET_STATS counts reads, writes and bytes");
    uint32_t small;
    check(devctl(fd, DCMD_@NAME_C@_GET_STATS, &small, sizeof small, NULL) == EINVAL,
          "DCMD_@NAME_C@_GET_STATS into a buffer too small gives EINVAL");
    int ro = open(path, O_RDONLY);
    check(ro != -1 && devctl(ro, DCMD_@NAME_C@_RESET, NULL, 0, NULL) == EBADF,
          "DCMD_@NAME_C@_RESET needs the device open for writing");
    if (ro != -1) close(ro);
    check(devctl(fd, DCMD_@NAME_C@_RESET, NULL, 0, NULL) == EOK, "DCMD_@NAME_C@_RESET is accepted");
    check(devctl(fd, __DION(_DCMD_MISC, 0x7f), NULL, 0, NULL) == ENOTTY, "an unknown command gives ENOTTY");
    close(fd);
    fd = open(path, O_RDONLY);
    struct @name_c@_stats after;
    check(fd != -1 && devctl(fd, DCMD_@NAME_C@_GET_STATS, &after, sizeof after, NULL) == EOK && after.reads == 0 &&
              after.writes == 0 && after.bytes == 0,
          "after a reset the counters are 0");
    if (fd != -1) close(fd);
    check(read_all(path, buf, sizeof buf) == 0, "after a reset the device is empty");

    kill(pid, SIGTERM);
    int status;
    check(waitpid(pid, &status, 0) == pid, "the server stops");
    // The process manager takes the path away once the server has ended, which can be a moment
    // after waitpid() returns.
    int gone = 0;
    for (int i = 0; i < 100 && !(gone = stat(path, &st) == -1 && errno == ENOENT); i++) sleep_ms(50);
    check(gone, "the device goes away with its server");
    printf("@name@_test: %d failure%s\n", failures, failures == 1 ? "" : "s");
    return failures;
}
