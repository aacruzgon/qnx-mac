// For tests/debug-tests.sh: two threads call tick() for ever. A conditional breakpoint there that is
// never true (break tick if id == 99) sets off the SDP's GDB's internal error within seconds, as GDB
// steps each thread over the breakpoint (README, "When GDB crashes"): a crash to test qnx-mac's report.
#include <pthread.h>

static volatile long sink;

static long tick(int id, long n) {
    sink += id + n;
    return sink;
}

static void *worker(void *arg) {
    int id = (int)(long)arg;
    for (long n = 0;; n++) tick(id, n);
    return 0;
}

int main(void) {
    pthread_t threads[2];
    for (long i = 0; i < 2; i++) pthread_create(&threads[i], 0, worker, (void *)(i + 1));
    for (int i = 0; i < 2; i++) pthread_join(threads[i], 0);
    return 0;
}
