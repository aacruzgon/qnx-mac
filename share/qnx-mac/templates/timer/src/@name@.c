// @name@: does a task at a fixed rate, driven by a timer's pulses (src/ticker.c), until it has done
// it a number of times or is told to stop with Ctrl-C or SIGTERM.
//
// Usage: @name@ [-p period_ms] [-n ticks]
//   -p period_ms  the period, in milliseconds (default 100)
//   -n ticks      stop after this many ticks (default 0: until stopped)
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "@name@/@name@.h"

static struct @name_c@_ticker ticker;

// SIGINT and SIGTERM end the run cleanly, through the ticker's stop pulse.
static void on_signal(int signo) {
    (void)signo;
    @name_c@_stop(&ticker);
}

// The periodic task: replace it with yours. It runs in the ticker's thread, at
// @NAME_C@_TICK_PRIORITY, so it must finish well within a period.
static void tick(uint32_t n, uint64_t now_ns, void *arg) {
    uint32_t every = *(uint32_t *)arg;
    if (n % every == 0) {
        printf("tick %u at %llu.%03llu s\n", n, (unsigned long long)(now_ns / 1000000000u),
               (unsigned long long)(now_ns / 1000000u % 1000u));
        fflush(stdout);
    }
}

int main(int argc, char **argv) {
    long period_ms = 100, count = 0;
    int opt;
    while ((opt = getopt(argc, argv, "p:n:")) != -1) {
        char *end;
        long value = strtol(optarg ? optarg : "", &end, 10);
        if ((opt != 'p' && opt != 'n') || *end != '\0' || value < (opt == 'p' ? 1 : 0)) {
            fprintf(stderr, "usage: %s [-p period_ms] [-n ticks]\n", argv[0]);
            return 2;
        }
        if (opt == 'p') period_ms = value;
        else count = value;
    }

    if (@name_c@_open(&ticker, (uint64_t)period_ms * 1000000u) == -1) {
        perror("@name@: setting up the timer");
        return 1;
    }
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_signal;
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);

    // Print about once a second.
    uint32_t every = period_ms >= 1000 ? 1 : (uint32_t)(1000 / period_ms);
    printf("@name@: a tick every %ld ms%s\n", period_ms, count ? "" : "; Ctrl-C stops");
    fflush(stdout);
    struct @name_c@_result result;
    if (@name_c@_run(&ticker, (uint32_t)count, tick, &every, &result) == -1) {
        perror("@name@: MsgReceivePulse");
        return 1;
    }
    @name_c@_close(&ticker);
    printf("@name@: %u ticks in %.3f s, %u late (the latest %.3f ms after it was due)%s\n", result.ticks,
           result.elapsed_ns / 1e9, result.late, result.max_late_ns / 1e6, result.stopped ? ", stopped" : "");
    return 0;
}
