// For tests/debug-tests.sh: two threads reach the same line at the same moment, each on its own CPU,
// so that a breakpoint there traps in both before QNX has stopped the program for the first. Line
// numbers matter: the test sets its breakpoint at the line marked below. With "raise" or "brk", it
// traps on its own instead, as a SIGTRAP that qnx-mac must pass on.
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

static atomic_int ready, go;
static atomic_long total;

static void *worker(void *arg) {
    long id = (long)arg;
    atomic_fetch_add(&ready, 1);
    // Both spin, so both are running when the first lets them go: main is waiting in pthread_join.
    if (id == 1) {
        while (atomic_load(&ready) < 2) {
        }
        atomic_store(&go, 1);
    } else {
        while (!atomic_load(&go)) {
        }
    }
    atomic_fetch_add(&total, id);  // line 26: the breakpoint the test sets
    return NULL;
}

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "raise") == 0) raise(SIGTRAP);
    if (argc > 1 && strcmp(argv[1], "brk") == 0) __builtin_trap();
    pthread_t threads[2];
    for (long i = 0; i < 2; i++) pthread_create(&threads[i], NULL, worker, (void *)(i + 1));
    for (int i = 0; i < 2; i++) pthread_join(threads[i], NULL);
    printf("total=%ld\n", atomic_load(&total));
    return 0;
}
