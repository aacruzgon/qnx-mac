/* The test program of code coverage (tests/coverage.sh; first written for docs/design/coverage.md's
 * spike): branches with known counts, a shared library of its own, threads, fork(), and the ways a
 * program can end without returning from main.
 *
 * Usage: covspike <mode> [<file>]
 *   all       branches, the library, 4 threads and a forked child, then returns from main
 *   threads   only the 4 threads, 250000 iterations each
 *   crash     the branches, then a SIGSEGV
 *   abort     the branches, then abort()
 *   _exit     the branches, then _exit(3), which runs no atexit handlers
 *   hang      the branches, then sleeps until killed (main never returns)
 *   dump      the branches, then writes the profile with __llvm_profile_write_file() and prints it
 *             gzipped and in base64 between markers, as a one-shot run would bring it back
 *   flush     the branches, then __llvm_profile_write_file() (a program that never ends can
 *             flush its profile itself), then hangs
 *   bench <n> n rounds of the branches, for the cost measurement
 *   merge <n> n children that each run the branches once, then exit at the same moment, so that
 *             their profiles are merged into one file at once (LLVM_PROFILE_FILE's %m) under the
 *             runtime's file lock: the branches count n times, and the parent's lines once
 *
 * The comments that start with "count:" give the count each line must have after `covspike all`;
 * check-counts.pl reads them. */
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#include "covlib.h"

#ifdef COVSPIKE_PROFILE
/* The profile runtime's documented interface (compiler-rt/include/profile/instr_prof_interface.h). */
int __llvm_profile_write_file(void);
void __llvm_profile_set_filename(const char *name);
#endif

#define ROUND 1000
#define THREADS 4
#define ITERATIONS 250000

static volatile long sink;
/* Read once per round, so that -O2 can't fold the rounds of the benchmark into one. */
static volatile int offset;

static int classify(int i) {
  if (i % 2 == 0) {
    return 2; /* count: even 500 */
  }
  if (i % 3 == 0) {
    return 3; /* count: odd-three 167 */
  }
  return 1; /* count: other 333 */
}

static long branches(void) {
  long total = 0;
  int base = offset;
  for (int i = 0; i < ROUND; i++) {
    total += classify(base + i);
  }
  return total;
}

static void *worker(void *arg) {
  long n = (long)arg;
  for (long i = 0; i < n; i++) {
    sink += i; /* count: worker 1000000 */
  }
  return NULL;
}

static void threads(void) {
  pthread_t t[THREADS];
  for (int i = 0; i < THREADS; i++) {
    if (pthread_create(&t[i], NULL, worker, (void *)(long)ITERATIONS) != 0) {
      perror("pthread_create"); /* count: thread-fail 0 */
      exit(1);
    }
  }
  for (int i = 0; i < THREADS; i++) {
    pthread_join(t[i], NULL);
  }
}

static void child_work(void) {
  for (int i = 0; i < 7; i++) {
    sink += i; /* count: child 7 */
  }
}

static void fork_child(void) {
  pid_t pid = fork();
  if (pid < 0) {
    perror("fork"); /* count: fork-fail 0 */
    exit(1);
  }
  if (pid == 0) {
    child_work();
    exit(0); /* count: child-exit 1 */
  }
  int status;
  waitpid(pid, &status, 0); /* count: parent-wait 1 */
}

static void never_called(void) {
  puts("never"); /* count: never 0 */
}

int main(int argc, char **argv) {
  const char *mode = argc > 1 ? argv[1] : "all";
  if (strcmp(mode, "bench") == 0) {
    long rounds = argc > 2 ? atol(argv[2]) : 1000;
    long total = 0;
    for (long r = 0; r < rounds; r++) {
      total += branches();
    }
    printf("covspike: bench %ld rounds: %ld\n", rounds, total);
    return 0;
  }
  if (strcmp(mode, "merge") == 0) {
    int n = argc > 2 ? atoi(argv[2]) : 16;
    int gate[2];
    if (pipe(gate) != 0) {
      perror("pipe");
      return 1;
    }
    for (int i = 0; i < n; i++) {
      pid_t pid = fork();
      if (pid < 0) {
        perror("fork");
        return 1;
      }
      if (pid == 0) {
        char byte;
        close(gate[1]);
        sink += branches();
        /* Every child waits here until the parent has started them all, then exits with the others. */
        (void)read(gate[0], &byte, 1);
        exit(0);
      }
    }
    close(gate[0]);
    close(gate[1]);
    int failed = 0;
    for (int i = 0; i < n; i++) {
      int status;
      if (wait(&status) < 0 || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        failed++;
      }
    }
    printf("covspike: merge: %d children, %d failed\n", n, failed);
    return failed != 0;
  }
  if (strcmp(mode, "threads") == 0) {
    threads();
    printf("covspike: threads done\n");
    return 0;
  }
  long total = branches();
  printf("covspike: %s: branches %ld\n", mode, total);
  fflush(stdout);
  if (strcmp(mode, "all") == 0) {
    int fives = 0;
    long sum = covlib_sum(ROUND, &fives);
    threads();
    fork_child();
    printf("covspike: library %ld, %d fives; threads and child done\n", sum, fives);
  } else if (strcmp(mode, "crash") == 0) {
    *(volatile int *)(long)argc = 0;
  } else if (strcmp(mode, "abort") == 0) {
    abort();
  } else if (strcmp(mode, "_exit") == 0) {
    _exit(3);
  } else if (strcmp(mode, "hang") == 0) {
    for (;;) {
      sleep(1);
    }
#ifdef COVSPIKE_PROFILE
  } else if (strcmp(mode, "flush") == 0) {
    __llvm_profile_write_file();
    printf("covspike: flushed\n");
    fflush(stdout);
    for (;;) {
      sleep(1);
    }
  } else if (strcmp(mode, "dump") == 0) {
    const char *file = argc > 2 ? argv[2] : "/tmp/covspike-dump.profraw";
    __llvm_profile_set_filename(file);
    if (__llvm_profile_write_file() != 0) {
      fprintf(stderr, "covspike: can't write %s\n", file);
      return 1;
    }
    /* What a one-shot run's script would do after the program: as the core and librcheck's events
     * come back (bin/qnx-mac, Memcheck.pm). */
    char command[512];
    snprintf(command, sizeof command,
             "echo covspike-profile $(wc -c <'%s'); gzip -1 -c '%s' | base64 | sed 's/^/:/'; "
             "echo covspike-profile-end",
             file, file);
    fflush(stdout);
    return system(command) == 0 ? 0 : 1;
#endif
  } else if (strcmp(mode, "never") == 0) {
    never_called();
  }
  return 0;
}
