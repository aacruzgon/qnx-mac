// memo_test: starts the memo server on a path of its own, uses the device as programs would, and
// stops the server. Prints "ok" or "not ok" for each check, and exits with the number of failures.
//
// qnx-mac run --file build/memo --file build/memo_client build/memo_test
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <limits.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "memo.h"

extern char **environ;
static int failures;
static char path[64];

static void check(int ok, const char *what) {
    printf("%s - %s\n", ok ? "ok" : "not ok", what);
    if (!ok) failures++;
}

static void sleep_ms(long ms) {
    struct timespec t = {ms / 1000, (ms % 1000) * 1000000L};
    nanosleep(&t, NULL);
}

// Reads the whole device into buf, as a string; returns its length, or -1.
static ssize_t read_memo(char *buf, size_t size) {
    int fd = open(path, O_RDONLY);
    if (fd == -1) return -1;
    ssize_t n = read(fd, buf, size - 1);
    close(fd);
    if (n >= 0) buf[n] = '\0';
    return n;
}

// Writes text to the device; returns what write() returned.
static ssize_t write_memo(const char *text, size_t length) {
    int fd = open(path, O_WRONLY);
    if (fd == -1) return -1;
    ssize_t n = write(fd, text, length);
    close(fd);
    return n;
}

// Runs a program and returns its exit status, or -1. With a uid other than -1, runs it as that
// user and group, as an ordinary user would.
static int run(char *const argv[], int uid) {
    pid_t pid = fork();
    if (pid == -1) return -1;
    if (pid == 0) {
        if (uid != -1 && (setgid((gid_t)uid) == -1 || setuid((uid_t)uid) == -1)) _exit(126);
        execv(argv[0], argv);
        _exit(127);
    }
    int status;
    if (waitpid(pid, &status, 0) != pid || !WIFEXITED(status)) return -1;
    return WEXITSTATUS(status);
}

int main(int argc, char **argv) {
    (void)argc;
    setvbuf(stdout, NULL, _IOLBF, 0);
    char self[PATH_MAX], server[PATH_MAX], client[PATH_MAX];
    snprintf(self, sizeof self, "%s", argv[0]);
    const char *dir = dirname(self);
    snprintf(server, sizeof server, "%s/memo", dir);
    snprintf(client, sizeof client, "%s/memo_client", dir);
    // A path of the test's own, so that a server you left running doesn't answer instead.
    snprintf(path, sizeof path, "/dev/memo-test-%d", (int)getpid());

    pid_t pid;
    char *server_argv[] = {server, path, NULL};
    check(posix_spawn(&pid, server, NULL, NULL, server_argv, environ) == 0, "the server starts");
    // The path appears once the server has called resmgr_attach().
    struct stat st;
    int up = 0;
    for (int i = 0; i < 100 && !(up = stat(path, &st) == 0); i++) sleep_ms(50);
    check(up, "the device appears");
    if (!up) {
        kill(pid, SIGTERM);
        return 1;
    }
    check(S_ISCHR(st.st_mode) && (st.st_mode & 0777) == 0666, "it is a character device that everyone may use");

    char buf[MEMO_MAX + 1];
    check(read_memo(buf, sizeof buf) == 12 && strcmp(buf, "no memo yet\n") == 0, "a new device reads as no memo yet");
    check(write_memo("buy milk\n", 9) == 9, "write() takes the whole memo");
    check(read_memo(buf, sizeof buf) == 9 && strcmp(buf, "buy milk\n") == 0, "read() returns it");
    check(stat(path, &st) == 0 && st.st_size == 9, "stat() shows its size");

    // Each open() has its own offset.
    int a = open(path, O_RDONLY), b = open(path, O_RDONLY);
    char first[4], second[4];
    check(a != -1 && b != -1 && read(a, first, 4) == 4 && read(b, second, 4) == 4 && memcmp(first, "buy ", 4) == 0 &&
              memcmp(second, "buy ", 4) == 0 && read(a, first, 4) == 4 && memcmp(first, "milk", 4) == 0,
          "two readers have offsets of their own");
    if (a != -1) close(a);
    if (b != -1) close(b);

    static char big[MEMO_MAX + 1];
    memset(big, 'x', sizeof big);
    errno = 0;
    check(write_memo(big, sizeof big) == -1 && errno == EFBIG, "a memo longer than MEMO_MAX gives EFBIG");
    check(write_memo(big, MEMO_MAX) == MEMO_MAX, "a memo of MEMO_MAX bytes fits");
    int fd = open(path, O_RDONLY);
    errno = 0;
    check(fd != -1 && write(fd, "x", 1) == -1 && errno == EBADF, "write() needs the device open for writing");
    if (fd != -1) close(fd);
    fd = open(path, O_WRONLY);
    errno = 0;
    check(fd != -1 && read(fd, buf, 1) == -1 && errno == EBADF, "read() needs the device open for reading");
    if (fd != -1) close(fd);

    char *client_argv[] = {client, "call home", path, NULL};
    check(run(client_argv, -1) == 0 && read_memo(buf, sizeof buf) == 10 && strcmp(buf, "call home\n") == 0,
          "memo_client leaves a memo with write() and reads it back");
    check(run(server_argv, -1) == 1, "a second server refuses the path, which exists");

    // An ordinary user (uid 1000 is qnxuser in the VM) can't take over a path.
    char other[80];
    snprintf(other, sizeof other, "%s-user", path);
    char *user_argv[] = {server, other, NULL};
    check(run(user_argv, 1000) == 1 && stat(other, &st) == -1, "an ordinary user can't attach a path");

    kill(pid, SIGTERM);
    int status;
    check(waitpid(pid, &status, 0) == pid, "the server stops");
    // QNX takes the path away once the server has ended, which can be a moment after waitpid().
    int gone = 0;
    for (int i = 0; i < 100 && !(gone = stat(path, &st) == -1 && errno == ENOENT); i++) sleep_ms(50);
    check(gone, "the device goes away with its server");
    printf("memo_test: %d failure%s\n", failures, failures == 1 ? "" : "s");
    return failures;
}
