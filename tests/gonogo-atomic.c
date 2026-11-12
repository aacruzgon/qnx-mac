// Checks <atomic.h> on QNX 8.0: the libc functions and the inline llsc_ and lse_ families, in C and C++
// (it's valid as both), and built with both qnx-clang and qcc. Two kinds of check:
//   - "atomic-table:" lines give each operation's result on fixed inputs. tests/target-tests.sh
//     compares them between the build by qnx-clang and the build by qcc.
//   - Threaded checks fail if an operation isn't atomic or returns the wrong value.
// Prints "gonogo: ok|FAIL <check>" lines and a final "gonogo: PASS|FAILED <program>".
#include <atomic.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef void (*void_op)(volatile unsigned*, unsigned);
typedef unsigned (*value_op)(volatile unsigned*, unsigned);

enum kind { ADD, SUB, SET, CLR, TOGGLE };

// The two function pointer types pin the argument and return types of every function: a different
// signature doesn't compile.
struct op {
    const char* name;
    enum kind kind;
    void_op plain;
    value_op value;
};

#define OPS(prefix)                                              \
    {#prefix "add", ADD, prefix##add, prefix##add_value},        \
        {#prefix "sub", SUB, prefix##sub, prefix##sub_value},    \
        {#prefix "set", SET, prefix##set, prefix##set_value},    \
        {#prefix "clr", CLR, prefix##clr, prefix##clr_value},    \
    {                                                            \
        #prefix "toggle", TOGGLE, prefix##toggle, prefix##toggle_value \
    }

static const struct op ops[] = {OPS(atomic_), OPS(llsc_atomic_), OPS(lse_atomic_)};
enum { OP_COUNT = sizeof ops / sizeof ops[0], FAMILY_OPS = 5 };

static int failures = 0;

static void report(const char* name, int ok) {
    printf("gonogo: %s %s\n", ok ? "ok" : "FAIL", name);
    if (!ok) {
        ++failures;
    }
}

static unsigned expected(enum kind kind, unsigned before, unsigned operand) {
    switch (kind) {
        case ADD:
            return before + operand;
        case SUB:
            return before - operand;
        case SET:
            return before | operand;
        case CLR:
            return before & ~operand;
        case TOGGLE:
            return before ^ operand;
    }
    return 0;
}

static const unsigned inputs[] = {0u, 1u, 0x80000000u, 0xffffffffu, 0xdeadbeefu, 0x0f0f0f0fu};
enum { INPUT_COUNT = sizeof inputs / sizeof inputs[0] };

// Fixed inputs through every function, on one thread. The lines let the qcc build's results be compared.
static int check_results(void) {
    int ok = 1;
    for (int i = 0; i < OP_COUNT; ++i) {
        for (int b = 0; b < INPUT_COUNT; ++b) {
            for (int o = 0; o < INPUT_COUNT; ++o) {
                const struct op* op = &ops[i];
                volatile unsigned word = inputs[b];
                unsigned previous = op->value(&word, inputs[o]);
                unsigned after_value = word;
                word = inputs[b];
                op->plain(&word, inputs[o]);
                unsigned after_plain = word;
                printf("atomic-table: %s %08x %08x -> %08x %08x %08x\n", op->name, inputs[b], inputs[o], previous,
                       after_value, after_plain);
                unsigned want = expected(op->kind, inputs[b], inputs[o]);
                ok = ok && previous == inputs[b] && after_value == want && after_plain == want;
            }
        }
    }
    return ok;
}

enum { THREADS = 4, ITERATIONS = 40000 };

struct shared {
    const struct op* family;
    volatile unsigned counter;
    volatile unsigned countdown;
    volatile unsigned bits;
    unsigned char* seen;
    unsigned char* seen_down;
    pthread_barrier_t start;
};

struct worker {
    struct shared* shared;
    int thread;
    int counter_failures;
    int bit_failures;
};

static void* worker_main(void* arg) {
    struct worker* self = (struct worker*)arg;
    struct shared* shared = self->shared;
    const struct op* family = shared->family;
    unsigned mine = 1u << self->thread;
    pthread_barrier_wait(&shared->start);
    for (int i = 0; i < ITERATIONS; ++i) {
        // Every _value add sees a different previous value only if each increment is atomic.
        unsigned previous = family[ADD].value(&shared->counter, 1);
        if (previous >= THREADS * 2u * ITERATIONS) {
            ++self->counter_failures;
        } else if (shared->seen[previous]++ != 0) {
            ++self->counter_failures;
        }
        family[ADD].plain(&shared->counter, 1);
        family[SUB].plain(&shared->counter, 1);
        family[ADD].plain(&shared->counter, 1);
        // The same for _value subtraction, counting down from the number of subtractions.
        unsigned before = family[SUB].value(&shared->countdown, 1);
        if (before == 0 || before > THREADS * (unsigned)ITERATIONS) {
            ++self->counter_failures;
        } else if (shared->seen_down[before - 1]++ != 0) {
            ++self->counter_failures;
        }
        // Each thread owns one bit of a shared word. A set, clear or toggle that isn't atomic loses
        // other threads' bits, and each thread sees its own bit change without having changed it.
        int bit_ok = (family[SET].value(&shared->bits, mine) & mine) == 0;
        bit_ok = bit_ok && (family[TOGGLE].value(&shared->bits, mine) & mine) != 0;
        bit_ok = bit_ok && (family[TOGGLE].value(&shared->bits, mine) & mine) == 0;
        bit_ok = bit_ok && (family[CLR].value(&shared->bits, mine) & mine) != 0;
        family[SET].plain(&shared->bits, mine);
        family[CLR].plain(&shared->bits, mine);
        if (!bit_ok) {
            ++self->bit_failures;
        }
    }
    return NULL;
}

static int check_threaded(const struct op* family) {
    struct shared shared;
    memset(&shared, 0, sizeof shared);
    shared.family = family;
    shared.seen = (unsigned char*)calloc(THREADS * 2u * ITERATIONS, 1);
    shared.seen_down = (unsigned char*)calloc(THREADS * (unsigned)ITERATIONS, 1);
    shared.countdown = THREADS * (unsigned)ITERATIONS;
    pthread_barrier_init(&shared.start, NULL, THREADS);
    pthread_t threads[THREADS];
    struct worker workers[THREADS];
    for (int i = 0; i < THREADS; ++i) {
        workers[i].shared = &shared;
        workers[i].thread = i;
        workers[i].counter_failures = 0;
        workers[i].bit_failures = 0;
        if (pthread_create(&threads[i], NULL, worker_main, &workers[i]) != 0) {
            return 0;
        }
    }
    int counter_failures = 0;
    int bit_failures = 0;
    for (int i = 0; i < THREADS; ++i) {
        pthread_join(threads[i], NULL);
        counter_failures += workers[i].counter_failures;
        bit_failures += workers[i].bit_failures;
    }
    unsigned want = THREADS * 2u * ITERATIONS;
    int ok = counter_failures == 0 && bit_failures == 0 && shared.counter == want && shared.countdown == 0 &&
             shared.bits == 0;
    if (!ok) {
        printf("gonogo: %s: %d wrong values, %d wrong bits, counter %u (expected %u), countdown %u, bits %08x\n",
               family[0].name, counter_failures, bit_failures, shared.counter, want, shared.countdown, shared.bits);
    }
    free(shared.seen);
    free(shared.seen_down);
    pthread_barrier_destroy(&shared.start);
    return ok;
}

int main(int argc, char** argv) {
    (void)argc;
    printf("gonogo: start %s\n", argv[0]);
    report("results-and-types", check_results());
    report("threaded-libc", check_threaded(&ops[0]));
    report("threaded-llsc", check_threaded(&ops[FAMILY_OPS]));
    report("threaded-lse", check_threaded(&ops[2 * FAMILY_OPS]));
    printf("gonogo: %s %s\n", failures == 0 ? "PASS" : "FAILED", argv[0]);
    return failures == 0 ? 0 : 1;
}
