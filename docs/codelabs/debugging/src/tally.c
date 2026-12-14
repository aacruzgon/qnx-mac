// tally: adds up numbers with worker threads. Each worker takes a share of the
// numbers, measures each one (slow work: 50 ms a number), and adds what it
// measured to a total that every worker shares.
//
// Usage: tally number...
// TALLY_THREADS in the environment says how many workers to start.
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

struct job {
    pthread_t thread;
    char *name;          // the worker's thread name: worker-1, worker-2, ...
    const long *values;  // the first of this worker's numbers
    size_t count;        // how many numbers this worker takes
};

static pthread_mutex_t total_lock = PTHREAD_MUTEX_INITIALIZER;
static long total;  // shared by every worker, guarded by total_lock

// The slow part: a stand-in for reading a sensor, 50 ms a number.
static long measure(long value) {
    struct timespec wait = {0, 50 * 1000 * 1000};
    nanosleep(&wait, NULL);
    return value;
}

static void *worker(void *arg) {
    struct job *job = arg;
    pthread_setname_np(pthread_self(), job->name);
    long sum = 0;
    for (size_t i = 0; i < job->count; i++) sum += measure(job->values[i]);
    // Only the update of the shared total needs the lock.
    pthread_mutex_lock(&total_lock);
    total += sum;
    pthread_mutex_unlock(&total_lock);
    return NULL;
}

static int parse(const char *text, long *value) {
    char *end;
    errno = 0;
    *value = strtol(text, &end, 10);
    return errno == 0 && end != text && *end == '\0';
}

static double now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

int main(int argc, char **argv) {
    const char *setting = getenv("TALLY_THREADS");
    int threads = setting ? atoi(setting) : 4;
    if (threads < 1) {
        fprintf(stderr, "tally: TALLY_THREADS must be a number above 0, not %s\n", setting);
        return 2;
    }
    size_t n = argc - 1;
    long *values = malloc(n * sizeof *values);
    for (size_t i = 0; i < n; i++) {
        if (!parse(argv[i + 1], &values[i])) {
            fprintf(stderr, "tally: not a number: %s\n", argv[i + 1]);
            return 2;
        }
    }

    double start = now();
    struct job *jobs = calloc(threads, sizeof *jobs);
    size_t share = n / threads, first = 0;
    for (int t = 0; t < threads; t++) {
        char name[16];
        snprintf(name, sizeof name, "worker-%d", t + 1);
        jobs[t].name = malloc(strlen(name) + 1);
        strcpy(jobs[t].name, name);
        // The first n % threads workers take one number more, so that every number is taken.
        jobs[t].values = values + first;
        jobs[t].count = (size_t)t < n % threads ? share + 1 : share;
        first += jobs[t].count;
        pthread_create(&jobs[t].thread, NULL, worker, &jobs[t]);
    }
    for (int t = 0; t < threads; t++) {
        pthread_join(jobs[t].thread, NULL);
        free(jobs[t].name);
    }

    printf("tally: n=%zu threads=%d total=%ld time=%.2fs\n", n, threads, total, now() - start);
    free(jobs);
    free(values);
    return 0;
}
