// The test of the @name@ server, run on QNX by ctest (through qnx-mac run). It needs no hardware:
// it opens a pseudo-terminal, a pair of devices in which what is written to one end (the "master")
// arrives at the other as if a serial device had sent it, and has the server read the other end.
// Then it writes lines the way a board would and reads /dev/@name@-test-<pid> as a client would.
// It prints one "ok" or "not ok" line per check and exits with the number of failures.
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
static char path[64];
static int board;  // the pseudo-terminal's master: what the test writes here, the server reads
static size_t sent;

static void check(int ok, const char *what) {
    printf("%s - %s\n", ok ? "ok" : "not ok", what);
    if (!ok) failures++;
}

static void sleep_ms(long ms) {
    struct timespec t = {ms / 1000, (ms % 1000) * 1000000L};
    nanosleep(&t, NULL);
}

// Sends bytes as the board would.
static void board_sends(const char *text) {
    size_t n = strlen(text);
    if (write(board, text, n) == (ssize_t)n) sent += n;
}

// What one open() and read() of a device give, as a string.
static const char *reading_at(const char *device) {
    static char buf[512];
    buf[0] = '\0';
    int fd = open(device, O_RDONLY);
    if (fd == -1) return "(open failed)";
    ssize_t n = read(fd, buf, sizeof buf - 1);
    close(fd);
    buf[n > 0 ? n : 0] = '\0';
    return buf;
}

static const char *reading(void) {
    return reading_at(path);
}

// Waits up to five seconds for a device to serve the reading expected.
static int serves_at(const char *device, const char *expected) {
    for (int i = 0; i < 100; i++) {
        if (strcmp(reading_at(device), expected) == 0) return 1;
        sleep_ms(50);
    }
    fprintf(stderr, "@name@_test: expected \"%s\", %s serves \"%s\"\n", expected, device, reading_at(device));
    return 0;
}

static int serves(const char *expected) {
    return serves_at(path, expected);
}

// A second server reading a FIFO: the device appears before anything writes to it, and when the
// writer goes away the server opens the FIFO again and takes the next writer's lines.
static void fifo_reconnects(const char *server) {
    char fifo[64], fifo_path[64];
    snprintf(fifo, sizeof fifo, "/tmp/@name@-test-%d.fifo", (int)getpid());
    snprintf(fifo_path, sizeof fifo_path, "%s-fifo", path);
    unlink(fifo);
    if (mkfifo(fifo, 0600) == -1) {
        check(0, "a FIFO stands in for a port that ends");
        return;
    }
    pid_t pid;
    char *argv[] = {(char *)server, "-d", fifo, "-p", fifo_path, NULL};
    int e = posix_spawn(&pid, server, NULL, NULL, argv, environ);
    struct stat st;
    int up = 0;
    for (int i = 0; e == 0 && i < 100 && !(up = stat(fifo_path, &st) == 0); i++) sleep_ms(50);
    check(up, "with a FIFO, the device appears before anything writes to it");
    int w = up ? open(fifo, O_WRONLY) : -1;
    if (w != -1 && write(w, "f=1\n", 4) != 4) perror("@name@_test: fifo");
    check(w != -1 && serves_at(fifo_path, "f=1\n"), "the FIFO's first writer's line is served");
    if (w != -1) close(w);
    // The server's read ends; it opens the FIFO again within a second, which lets this open() go on.
    w = up ? open(fifo, O_WRONLY) : -1;
    if (w != -1 && write(w, "f=2\n", 4) != 4) perror("@name@_test: fifo");
    check(w != -1 && serves_at(fifo_path, "f=2\n"), "after the writer went away, the next writer's line is served");
    struct @name_c@_stats stats;
    int fd = open(fifo_path, O_RDONLY);
    check(fd != -1 && devctl(fd, DCMD_@NAME_C@_GET_STATS, &stats, sizeof stats, NULL) == EOK && stats.reopens >= 1 &&
              stats.lines == 2,
          "the server counted the reopen");
    if (fd != -1) close(fd);
    if (w != -1) close(w);
    if (e == 0) {
        kill(pid, SIGTERM);
        waitpid(pid, NULL, 0);
    }
    unlink(fifo);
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
    snprintf(path, sizeof path, "/dev/@name@-test-%d", (int)getpid());
    char self[1024], server[1100];
    snprintf(self, sizeof self, "%s", argv[0]);
    snprintf(server, sizeof server, "%s/@name@", dirname(self));

    board = posix_openpt(O_RDWR | O_NOCTTY);
    char *port = board == -1 || grantpt(board) == -1 || unlockpt(board) == -1 ? NULL : ptsname(board);
    check(port != NULL, "a pseudo-terminal stands in for the board");
    if (port == NULL) return 1;

    // A line the board sent before the server started: the server must drop it, not serve it. The
    // test holds the other end open meanwhile, as a serial port's driver would: with no one there, a
    // write to the master would wait.
    int held = open(port, O_RDWR | O_NOCTTY);
    const char *stale = "t=-99.9\n";
    if (held == -1 || write(board, stale, strlen(stale)) != (ssize_t)strlen(stale)) perror("@name@_test: a stale line");

    pid_t pid;
    char *server_argv[] = {server, "-d", port, "-p", path, NULL};
    int e = posix_spawn(&pid, server, NULL, NULL, server_argv, environ);
    check(e == 0, "the server starts");
    if (e != 0) {
        fprintf(stderr, "@name@_test: %s: %s\n", server, strerror(e));
        return 1;
    }
    struct stat st;
    int up = 0;
    for (int i = 0; i < 100 && !(up = stat(path, &st) == 0); i++) sleep_ms(50);
    check(up, "the device appears");
    sleep_ms(200);
    check(strcmp(reading(), "") == 0, "with no reading yet it reads as empty: what came before is dropped");

    board_sends("t=21.5\r\n");
    check(serves("t=21.5\n"), "a line becomes the reading, without its \\r");
    check(second_server_refused(server_argv), "a second server refuses the path, which exists");
    check(serves("t=21.5\n"), "the first server still has the path");

    board_sends("t=21.6\nt=21");
    check(serves("t=21.6\n"), "the last complete line is the reading");
    sleep_ms(200);
    check(strcmp(reading(), "t=21.6\n") == 0, "half a line isn't a reading");
    board_sends(".7\n");
    check(serves("t=21.7\n"), "a line that arrives in parts is put together");

    char longline[@NAME_C@_LINE_MAX + 50];
    memset(longline, 'x', sizeof longline - 2);
    longline[sizeof longline - 2] = '\n';
    longline[sizeof longline - 1] = '\0';
    board_sends(longline);
    board_sends("\r\n\n");
    board_sends("t=22.0\n");
    check(serves("t=22.0\n"), "a line too long and blank lines are skipped");

    int fd = open(path, O_RDONLY);
    char buf[64];
    ssize_t first = fd == -1 ? -1 : read(fd, buf, sizeof buf);
    ssize_t second = fd == -1 ? -1 : read(fd, buf, sizeof buf);
    check(first == 7 && second == 0, "each open() reads one reading, then end of file");
    // A reader with a small buffer gets the whole reading in parts, even when a new line comes in
    // between.
    int part = open(path, O_RDONLY);
    char a[8] = {0}, b[16] = {0};
    ssize_t na = part == -1 ? -1 : read(part, a, 3);
    board_sends("t=23.0\n");
    check(serves("t=23.0\n"), "a new line becomes the reading");
    ssize_t nb = part == -1 ? -1 : read(part, b, sizeof b - 1);
    ssize_t nc = part == -1 ? -1 : read(part, b + (nb > 0 ? nb : 0), 4);
    if (part != -1) close(part);
    check(na == 3 && nb == 4 && nc == 0 && memcmp(a, "t=2", 3) == 0 && strcmp(b, "2.0\n") == 0,
          "short reads give the rest of the same reading, then end of file");
    struct @name_c@_stats stats;
    e = fd == -1 ? -1 : devctl(fd, DCMD_@NAME_C@_GET_STATS, &stats, sizeof stats, NULL);
    check(e == EOK && stats.lines == 5 && stats.dropped == 1 && stats.bytes == sent,
          "DCMD_@NAME_C@_GET_STATS counts lines, dropped lines and bytes");
    if (e == EOK) {
        printf("# lines %u, dropped %u, bytes %llu (sent %zu), reopens %u\n", stats.lines, stats.dropped,
               (unsigned long long)stats.bytes, sent, stats.reopens);
    }
    check(fd != -1 && devctl(fd, __DION(_DCMD_MISC, 0x7f), NULL, 0, NULL) == ENOTTY, "an unknown command gives ENOTTY");
    uint32_t small;
    check(fd != -1 && devctl(fd, DCMD_@NAME_C@_GET_STATS, &small, sizeof small, NULL) == EINVAL,
          "DCMD_@NAME_C@_GET_STATS into a buffer too small gives EINVAL");
    // Read-only: root may open it for writing, but a write gives EROFS; anyone else can't open it.
    int w = open(path, O_WRONLY);
    errno = 0;
    ssize_t written = w == -1 ? -1 : write(w, "x\n", 2);
    int write_error = errno;
    if (w != -1) close(w);
    check(w == -1 ? write_error == EACCES : (written == -1 && write_error == EROFS), "the device can't be written");
    if (fd != -1) close(fd);

    fifo_reconnects(server);

    kill(pid, SIGTERM);
    int status;
    check(waitpid(pid, &status, 0) == pid, "the server stops");
    // The process manager takes the path away once the server has ended, which can be a moment
    // after waitpid() returns.
    int gone = 0;
    for (int i = 0; i < 100 && !(gone = stat(path, &st) == -1 && errno == ENOENT); i++) sleep_ms(50);
    check(gone, "the device goes away with its server");
    close(board);
    if (held != -1) close(held);
    printf("@name@_test: %d failure%s\n", failures, failures == 1 ? "" : "s");
    return failures;
}
