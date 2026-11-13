// The test of @name@'s ticker, run on QNX by ctest (through qnx-mac run): 50 ticks of 10 ms, then a
// run ended by @name_c@_stop() from another thread. It checks the count and that time went forward
// as it should, not the jitter or latency of each tick: in QEMU, which emulates the CPU, those say
// more about the Mac than about QNX. It prints one "ok" or "not ok" line per check and exits with
// the number of failures.
//
//   qnx-mac run build/@name@_test
#include <pthread.h>
#include <stdio.h>
#include <time.h>

#include "@name@/@name@.h"

#define PERIOD_NS 10000000u  // 10 ms
#define TICKS 50

static int failures;

static void check(int ok, const char *what) {
    printf("%s - %s\n", ok ? "ok" : "not ok", what);
    if (!ok) failures++;
}

// Records that each tick's number follows the last one's.
static void count(uint32_t tick, uint64_t now_ns, void *arg) {
    (void)now_ns;
    uint32_t *last = arg;
    if (tick == *last + 1) *last = tick;
}

static void *stop_later(void *arg) {
    struct timespec t = {0, 100 * 1000000L};
    nanosleep(&t, NULL);
    @name_c@_stop(arg);
    return NULL;
}

int main(void) {
    struct @name_c@_ticker ticker;
    check(@name_c@_open(&ticker, PERIOD_NS) == 0, "the ticker is set up");

    struct @name_c@_result r;
    uint32_t last = 0;
    check(@name_c@_run(&ticker, TICKS, count, &last, &r) == 0, "a run of 50 ticks ends");
    printf("# %u ticks in %.1f ms; %u late, the latest %.2f ms after it was due\n", r.ticks, r.elapsed_ns / 1e6,
           r.late, r.max_late_ns / 1e6);
    check(r.ticks == TICKS && last == TICKS && !r.stopped, "every tick arrived, in order");
    check(r.early_ns == 0, "no tick came before it was due");
    // The last tick is due at 500 ms. Pulses are queued, never dropped, so a slow VM makes ticks
    // late rather than missing; a timer that lost ticks would take far longer.
    check(r.elapsed_ns >= (uint64_t)TICKS * PERIOD_NS && r.elapsed_ns < (uint64_t)TICKS * PERIOD_NS + 1000000000u,
          "50 ticks of 10 ms take 500 ms, give or take a VM's delays");

    // A run with no limit, stopped from another thread with the stop pulse. It starts 100 ms after
    // the last run ended: a timer left armed would have queued ticks meanwhile, which would arrive
    // at once, before they were due.
    struct timespec pause = {0, 100 * 1000000L};
    nanosleep(&pause, NULL);
    pthread_t thread;
    check(pthread_create(&thread, NULL, stop_later, &ticker) == 0, "a thread to stop the next run starts");
    last = 0;
    int status = @name_c@_run(&ticker, 0, count, &last, &r);
    pthread_join(thread, NULL);
    printf("# stopped after %u ticks in %.1f ms\n", r.ticks, r.elapsed_ns / 1e6);
    check(status == 0 && r.stopped && r.ticks >= 1 && r.ticks < TICKS, "@name_c@_stop() ends a run");
    check(r.early_ns == 0, "the timer was disarmed after the last run: no tick came early");

    @name_c@_close(&ticker);
    printf("@name@_test: %d failure%s\n", failures, failures == 1 ? "" : "s");
    return failures;
}
