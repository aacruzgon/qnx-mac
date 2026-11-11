// A program for tests/vm-tests.sh: what it does on QNX depends on its first argument, and it reports
// through its output and exit status, so the test can check how qnx-mac carried it out.
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

int main(int argc, char** argv) {
    const char* mode = argc > 1 ? argv[1] : "";
    if (strcmp(mode, "args") == 0) {
        // Prints each argument between [ and ], on its own line.
        for (int i = 2; i < argc; ++i) {
            printf("[%s]\n", argv[i]);
        }
        return 0;
    }
    if (strcmp(mode, "streams") == 0) {
        puts("to stdout");
        fflush(stdout);
        fputs("to stderr\n", stderr);
        return 3;
    }
    if (strcmp(mode, "bytes") == 0) {
        // Bytes that aren't valid UTF-8, a control character and an escape sequence.
        fputs("bad \xff\xfe utf8 \x01 ctrl \x1b[31m esc\n", stdout);
        fputs("bad \xc3 stderr \x02\n", stderr);
        return 0;
    }
    if (strcmp(mode, "exit") == 0) {
        return atoi(argv[2]);
    }
    if (strcmp(mode, "abort") == 0) {
        abort();
    }
    if (strcmp(mode, "sleep") == 0) {
        printf("sleeping as process %d\n", getpid());
        fflush(stdout);
        // A child in the same process group, to check that a timeout kills all of it.
        if (fork() == 0) {
            sleep(120);
            _exit(0);
        }
        sleep(120);
        return 0;
    }
    if (strcmp(mode, "stdin") == 0) {
        // Standard input must be empty, not left waiting for a terminal.
        char line[32];
        int got = fgets(line, sizeof line, stdin) != NULL;
        printf("stdin %s\n", got ? "had data" : "was empty");
        return got;
    }
    if (strcmp(mode, "file") == 0) {
        // A --file installed next to the program, found relative to argv[0].
        char path[1024];
        snprintf(path, sizeof path, "%s", argv[0]);
        char* slash = strrchr(path, '/');
        if (slash) {
            strcpy(slash + 1, argv[2]);
        }
        FILE* f = fopen(path, "r");
        if (!f) {
            printf("no file %s: %s\n", path, strerror(errno));
            return 1;
        }
        char line[128] = "";
        fgets(line, sizeof line, f);
        fclose(f);
        printf("file says: %s", line);
        return 0;
    }
    if (strcmp(mode, "whereami") == 0) {
        char cwd[1024] = "";
        getcwd(cwd, sizeof cwd);
        printf("%s\n%s\n", argv[0], cwd);
        return 0;
    }
    fprintf(stderr, "vm-probe: unknown mode\n");
    return 2;
}
