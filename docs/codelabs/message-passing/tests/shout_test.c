// shout_test: starts shout_server, talks to it as a client would, runs shout_client against it,
// and stops it. Prints "ok" or "not ok" for each check, and exits with the number of failures.
//
// qnx-mac run --file build/shout_server --file build/shout_client build/shout_test
#include <errno.h>
#include <libgen.h>
#include <limits.h>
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

#include "shout.h"

extern char **environ;
static int failures;

static void check(int ok, const char *what) {
    printf("%s - %s\n", ok ? "ok" : "not ok", what);
    if (!ok) failures++;
}

static void sleep_ms(long ms) {
    struct timespec t = {ms / 1000, (ms % 1000) * 1000000L};
    nanosleep(&t, NULL);
}

// Starts a program that is in the same directory as this one; returns its pid, or -1.
static pid_t start(const char *dir, const char *program, const char *arg) {
    char path[PATH_MAX];
    snprintf(path, sizeof path, "%s/%s", dir, program);
    char *argv[] = {path, (char *)arg, NULL};
    pid_t pid;
    return posix_spawn(&pid, path, NULL, NULL, argv, environ) == 0 ? pid : -1;
}

static int stats(int coid, struct shout_stats_reply *reply) {
    struct shout_header msg = {.type = SHOUT_MSG_STATS};
    return MsgSend(coid, &msg, sizeof msg, reply, sizeof *reply) == 0;
}

int main(int argc, char **argv) {
    (void)argc;
    setvbuf(stdout, NULL, _IOLBF, 0);
    char self[PATH_MAX];
    snprintf(self, sizeof self, "%s", argv[0]);
    const char *dir = dirname(self);

    // A name of the test's own, so that a server you left running doesn't answer instead.
    char name[64];
    snprintf(name, sizeof name, "shout-test-%d", (int)getpid());
    setenv("SHOUT_NAME", name, 1);

    pid_t server = start(dir, "shout_server", NULL);
    check(server != -1, "the server starts");
    // The name appears once the server has called name_attach().
    int coid = -1;
    for (int i = 0; i < 100 && (coid = name_open(name, 0)) == -1; i++) sleep_ms(50);
    check(coid != -1, "name_open() finds the server");
    if (coid == -1) {
        if (server != -1) kill(server, SIGTERM);
        return 1;
    }

    struct shout_upper msg = {.header = {.type = SHOUT_MSG_UPPER}, .text = "hello, qnx"};
    struct shout_upper_reply reply;
    check(MsgSend(coid, &msg, sizeof msg, &reply, sizeof reply) == 0 && strcmp(reply.text, "HELLO, QNX") == 0,
          "SHOUT_MSG_UPPER replies with the text in capitals");

    msg.text[0] = '\0';
    errno = 0;
    check(MsgSend(coid, &msg, sizeof msg, &reply, sizeof reply) == -1 && errno == EINVAL,
          "an empty text gives EINVAL");
    struct shout_header unknown = {.type = SHOUT_MSG_STATS + 1};
    errno = 0;
    check(MsgSend(coid, &unknown, sizeof unknown, NULL, 0) == -1 && errno == ENOSYS, "an unknown type gives ENOSYS");

    struct shout_stats_reply counters;
    check(stats(coid, &counters) && counters.shouts == 1 && counters.errors == 2,
          "SHOUT_MSG_STATS counts shouts and errors");

    check(MsgSendPulse(coid, -1, SHOUT_PULSE_RESET, 0) == 0, "MsgSendPulse() sends the reset pulse");
    // MsgSendPulse() doesn't wait for the server: ask until the counters are back to 0.
    int reset = 0;
    for (int i = 0; i < 100 && !reset; i++) {
        reset = stats(coid, &counters) && counters.shouts == 0 && counters.errors == 0;
        if (!reset) sleep_ms(50);
    }
    check(reset, "the pulse resets the counters");
    name_close(coid);

    pid_t client = start(dir, "shout_client", "from the test");
    int status = -1;
    check(client != -1 && waitpid(client, &status, 0) == client && WIFEXITED(status) && WEXITSTATUS(status) == 0,
          "shout_client talks to the server");

    kill(server, SIGTERM);
    check(waitpid(server, &status, 0) == server, "the server stops");
    printf("shout_test: %d failure%s\n", failures, failures == 1 ? "" : "s");
    return failures;
}
