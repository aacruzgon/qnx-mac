// A two-thread C++ program for tests/debug-tests.sh. Line numbers matter: the tests set breakpoints by
// line, so add nothing above the marked lines without changing them.
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string>
#include <string.h>
#include <unistd.h>
#include <vector>

struct Job {
    int id;
    long total;
    std::string label;
};

static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static long grand_total = 0;

static long compute(int id, int step) {
    long value = id * 100 + step;  // line 22: the breakpoint the tests set
    value *= 2;
    return value;
}

static void *worker(void *arg) {
    Job *job = static_cast<Job *>(arg);
    for (int step = 0; step < 2; step++) {
        long v = compute(job->id, step);
        job->total += v;
        pthread_mutex_lock(&mu);
        grand_total += v;
        pthread_mutex_unlock(&mu);
    }
    return nullptr;
}

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "args") == 0) {
        for (int i = 2; i < argc; i++) printf("arg %d [%s]\n", i - 2, argv[i]);
        return 0;
    }
    if (argc > 1 && strcmp(argv[1], "count") == 0) {
        // For a client that can't see the output: the number of arguments after "count" is the status.
        return argc - 2;
    }
    if (argc > 1 && strcmp(argv[1], "crash") == 0) {
        raise(SIGSEGV);
    }
    if (argc > 1 && strcmp(argv[1], "wait") == 0) {
        // The program for --attach: the only way out is being killed.
        printf("waiting pid=%d\n", (int)getpid());
        fflush(stdout);
        for (;;) sleep(1);
    }
    if (argc > 1 && strcmp(argv[1], "env") == 0) {
        // The variables named after "env", for --env.
        for (int i = 2; i < argc; i++) {
            const char *value = getenv(argv[i]);
            printf("env %s [%s]\n", argv[i], value ? value : "(unset)");
        }
        return 0;
    }
    std::vector<Job> jobs{{1, 0, "alpha"}, {2, 0, "beta"}};
    pthread_t threads[2];
    for (int i = 0; i < 2; i++) pthread_create(&threads[i], nullptr, worker, &jobs[i]);
    for (int i = 0; i < 2; i++) pthread_join(threads[i], nullptr);
    printf("grand_total=%ld\n", grand_total);
    return 0;
}
