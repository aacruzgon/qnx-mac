// A program that runs until it is stopped, for the pause and breakpoint tests (tests/vscode-core.sh):
// main alone, or main and one more thread, each in a sleep loop, or main starting short-lived threads
// one after another. Usage: spin [1|2|churn]
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static volatile long laps;

static void *loop(void *arg) {
    (void)arg;
    for (;;) {
        laps++;  // the breakpoint tests/vscode-core.sh sets
        usleep(20000);
    }
    return NULL;
}

static void *brief(void *arg) {
    (void)arg;
    laps++;  // the breakpoint in a short-lived thread
    usleep(5000);
    return NULL;
}

int main(int argc, char **argv) {
    const char *mode = argc > 1 ? argv[1] : "1";
    if (strcmp(mode, "churn") == 0) {
        // A thread starts and ends every 50 ms, each with the thread id of the one before: GDB reports
        // the first one created, and takes each later one for it ("Thread ... already exists!").
        for (;;) {
            pthread_t t;
            if (pthread_create(&t, NULL, brief, NULL) == 0) pthread_join(t, NULL);
            usleep(50000);  // the breakpoint in main, with no other thread alive
        }
    }
    if (strcmp(mode, "2") == 0) {
        pthread_t t;
        pthread_create(&t, NULL, loop, NULL);
    }
    printf("spinning\n");
    fflush(stdout);
    loop(NULL);
    return 0;
}
