// The test of the @name@ server, run on QNX by ctest (through qnx-mac run). It starts the server,
// which qnx-mac run installs next to it with the client, under a name of its own (so that two runs
// at once, or a server you left running, don't meet), sends it messages and pulses as a client
// would, runs @name@_client against it, and stops it. It prints one "ok" or "not ok" line per check
// and exits with the number of failures.
//
//   qnx-mac run --file build/@name@ --file build/@name@_client build/@name@_test
#include <errno.h>
#include <libgen.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/dispatch.h>
#include <sys/neutrino.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "@name@/@name@.h"

extern char **environ;
static int failures;
static char name[64];

static void check(int ok, const char *what) {
    printf("%s - %s\n", ok ? "ok" : "not ok", what);
    if (!ok) failures++;
}

static void sleep_ms(long ms) {
    struct timespec t = {ms / 1000, (ms % 1000) * 1000000L};
    nanosleep(&t, NULL);
}

static long add(int coid, int32_t value, int64_t *total) {
    struct @name_c@_add msg = {.header = {.type = @NAME_C@_MSG_ADD}, .value = value};
    struct @name_c@_add_reply reply;
    long status = MsgSend(coid, &msg, sizeof msg, &reply, sizeof reply);
    if (status != -1) *total = reply.total;
    return status;
}

// Asks for the server's counters until `done` says they are as expected, for up to five seconds:
// a pulse or a disconnect reaches the server on its own time, after the call that sent it returned.
static int stats_until(int coid, struct @name_c@_stats_reply *reply, int (*done)(const struct @name_c@_stats_reply *)) {
    struct @name_c@_stats msg = {.header = {.type = @NAME_C@_MSG_STATS}};
    for (int i = 0; i < 100; i++) {
        if (MsgSend(coid, &msg, sizeof msg, reply, sizeof *reply) == -1) return 0;
        if (done(reply)) return 1;
        sleep_ms(50);
    }
    return 0;
}

static int was_reset(const struct @name_c@_stats_reply *r) { return r->resets == 1; }
static int saw_disconnect(const struct @name_c@_stats_reply *r) { return r->disconnects == 1; }
static int saw_client(const struct @name_c@_stats_reply *r) { return r->disconnects == 2 && r->resets == 2; }

// Runs a program next to this one with the arguments given; returns its exit status, or -1.
static int run(const char *dir, const char *program, char *const args[]) {
    char path[1100];
    snprintf(path, sizeof path, "%s/%s", dir, program);
    char *argv[8] = {path};
    for (int i = 0; args[i] != NULL && i < 6; i++) argv[i + 1] = args[i];
    pid_t pid;
    int status;
    if (posix_spawn(&pid, path, NULL, NULL, argv, environ) != 0) return -1;
    if (waitpid(pid, &status, 0) != pid || !WIFEXITED(status)) return -1;
    return WEXITSTATUS(status);
}

int main(int argc, char **argv) {
    (void)argc;
    snprintf(name, sizeof name, "@name@-test-%d", (int)getpid());
    char self[1024], dir[1024], server[1100];
    snprintf(self, sizeof self, "%s", argv[0]);
    snprintf(dir, sizeof dir, "%s", dirname(self));
    snprintf(server, sizeof server, "%s/@name@", dir);

    pid_t pid;
    char *server_argv[] = {server, "-n", name, NULL};
    int e = posix_spawn(&pid, server, NULL, NULL, server_argv, environ);
    check(e == 0, "the server starts");
    if (e != 0) {
        fprintf(stderr, "@name@_test: %s: %s\n", server, strerror(e));
        return 1;
    }
    int coid = -1;
    for (int i = 0; i < 100 && (coid = name_open(name, 0)) == -1; i++) sleep_ms(50);
    check(coid != -1, "name_open() finds the server");
    if (coid == -1) {
        kill(pid, SIGTERM);
        return 1;
    }

    int64_t total = 0;
    check(add(coid, 2, &total) == 0 && total == 2, "MSG_ADD replies with the total");
    check(add(coid, 40, &total) == 0 && total == 42, "the total runs on");

    struct @name_c@_add bad = {.header = {.type = @NAME_C@_MSG_ADD, .subtype = 9}, .value = 1};
    errno = 0;
    check(MsgSend(coid, &bad, sizeof bad, NULL, 0) == -1 && errno == EINVAL, "an unknown subtype gives EINVAL");
    struct @name_c@_header unknown = {.type = @NAME_C@_MSG_STATS + 100};
    errno = 0;
    check(MsgSend(coid, &unknown, sizeof unknown, NULL, 0) == -1 && errno == ENOSYS, "an unknown type gives ENOSYS");
    struct @name_c@_header short_add = {.type = @NAME_C@_MSG_ADD};
    errno = 0;
    check(MsgSend(coid, &short_add, sizeof short_add, NULL, 0) == -1 && errno == EBADMSG, "a short message gives EBADMSG");

    struct @name_c@_stats_reply stats;
    check(MsgSendPulse(coid, -1, @NAME_C@_PULSE_RESET, 0) == 0, "MsgSendPulse() sends a pulse");
    check(stats_until(coid, &stats, was_reset) && stats.total == 0, "the pulse resets the total");
    name_close(coid);

    coid = name_open(name, 0);
    check(coid != -1 && stats_until(coid, &stats, saw_disconnect), "the server sees a client go away");

    char *bad_args[] = {"-n", name, "5x", NULL};
    check(run(dir, "@name@_client", bad_args) == 2, "@name@_client refuses a value that isn't a number");
    char *client_args[] = {"-n", name, "5", "7", NULL};
    check(run(dir, "@name@_client", client_args) == 0, "@name@_client talks to the server");
    check(coid != -1 && stats_until(coid, &stats, saw_client) && stats.requests >= 7,
          "the server answered the client, and saw its pulse and its going");
    printf("# total %lld, %u requests, %u resets, %u clients gone\n", (long long)stats.total, stats.requests,
           stats.resets, stats.disconnects);
    if (coid != -1) name_close(coid);

    kill(pid, SIGTERM);
    int status;
    check(waitpid(pid, &status, 0) == pid, "the server stops");
    // The name goes once the server has ended, which can be a moment after waitpid() returns.
    int gone = 0;
    for (int i = 0; i < 100 && !gone; i++) {
        errno = 0;
        int left = name_open(name, 0);
        if (left == -1) {
            gone = errno == ENOENT;
        } else {
            name_close(left);
            sleep_ms(50);
        }
    }
    check(gone, "the name goes away with its server");
    printf("@name@_test: %d failure%s\n", failures, failures == 1 ? "" : "s");
    return failures;
}
