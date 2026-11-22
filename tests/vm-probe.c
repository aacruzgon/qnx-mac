// A program for tests/vm-tests.sh: what it does on QNX depends on its first argument, and it reports
// through its output and exit status, so the test can check how qnx-mac carried it out.
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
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
    if (strcmp(mode, "stop") == 0 || strcmp(mode, "stopped-by") == 0 || strcmp(mode, "waitstop") == 0) {
        // stop <signal>: stops itself with that signal (STOP, TSTP, TTIN or TTOU). stopped-by <signal>:
        // a child sends it to this process. waitstop <signal>: a child stops itself, and this process
        // prints what waitpid(WUNTRACED) says of it. A process that is continued prints "continued"
        // and exits 7.
        const char* name = argc > 2 ? argv[2] : "STOP";
        int sig = strcmp(name, "TSTP") == 0 ? SIGTSTP
                : strcmp(name, "TTIN") == 0 ? SIGTTIN
                : strcmp(name, "TTOU") == 0 ? SIGTTOU
                : SIGSTOP;
        printf("stopping with SIG%s (%d) as process %d\n", name, sig, getpid());
        fflush(stdout);
        if (strcmp(mode, "waitstop") == 0) {
            pid_t child = fork();
            if (child == 0) {
                raise(sig);
                _exit(7);
            }
            int status = 0;
            pid_t got = waitpid(child, &status, WUNTRACED);
            printf("waitpid %d status 0x%x stopped %d stopsig %d exited %d signaled %d\n", got == child, status,
                   WIFSTOPPED(status), WIFSTOPPED(status) ? WSTOPSIG(status) : 0, WIFEXITED(status),
                   WIFSIGNALED(status));
            kill(child, SIGKILL);
            waitpid(child, &status, 0);
            return 0;
        }
        if (strcmp(mode, "stopped-by") == 0) {
            pid_t parent = getpid();
            if (fork() == 0) {
                kill(parent, sig);
                _exit(0);
            }
            sleep(30);
        } else {
            raise(sig);
        }
        puts("continued");
        return 7;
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
    if (strcmp(mode, "orphan") == 0 || strcmp(mode, "daemon") == 0) {
        // A child that outlives the program: in its process group (orphan), or in a session of its
        // own (daemon), which qnx-mac can't tell from any other process on QNX.
        pid_t child = fork();
        if (child == 0) {
            if (strcmp(mode, "daemon") == 0) {
                setsid();
            }
            sleep(60);
            _exit(0);
        }
        printf("left child %d\n", (int)child);
        return 0;
    }
    if (strcmp(mode, "env") == 0) {
        // The environment, one variable per line, sorted by the test.
        extern char** environ;
        for (char** e = environ; *e; ++e) {
            printf("%s\n", *e);
        }
        return 0;
    }
    if (strcmp(mode, "cr") == 0) {
        // Carriage returns at the end of lines, in the middle, and alone.
        fputs("a\r\nb\rc\n\r\nd\r", stdout);
        return 0;
    }
    if (strcmp(mode, "big") == 0) {
        // argv[2] megabytes on standard output, in lines of 64 characters, and a tenth as much on
        // standard error.
        long bytes = atol(argv[2]) * 1024 * 1024;
        char line[65];
        for (long i = 0; i < bytes / 64; ++i) {
            snprintf(line, sizeof line, "%010ld %052d", i, 0);
            line[63] = '\n';
            fwrite(line, 1, 64, i % 10 == 9 ? stderr : stdout);
        }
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
