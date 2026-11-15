/* One memory bug per mode, for checking what qnx-mac run --memcheck (QNX's librcheck) catches on
 * QNX 8.0 (tests/target-tests.sh, tests/memcheck.sh; docs/design/memcheck.md).
 *
 *   qnx-clang -g -O0 memerr.c -o memerr
 *   memerr overflow|overflow-store|underflow|uaf|double-free|bad-free|realloc|threads|leak|stack|global|clean
 *   qnx-mac run --memcheck memerr overflow
 */
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static char global_buffer[16];
static volatile int sink;

/* noinline so that the compiler can't see the bug and drop or fold it. */
__attribute__((noinline)) static void write_past(char *p, size_t n) { memset(p, 'x', n); }
__attribute__((noinline)) static void store_past(char *p, size_t from, size_t to) { for (size_t i = from; i < to; i++) p[i] = (char)i; }
__attribute__((noinline)) static int read_at(const char *p, long i) { return p[i]; }

/* Not static: a global the compiler must keep, so the 4th block stays reachable. */
void *kept;

/* Each thread overruns a block of its own through memset. */
static void *overrun(void *arg) {
  char *p = malloc(16);
  write_past(p, 20 + (size_t)arg);
  free(p);
  return NULL;
}

int main(int argc, char **argv) {
  const char *mode = argc > 1 ? argv[1] : "clean";
  printf("memerr: %s\n", mode);
  fflush(stdout);
  if (!strcmp(mode, "overflow")) {          /* heap buffer overflow: 4 bytes past a 32-byte block */
    char *p = malloc(32);
    write_past(p, 36);
    free(p);
  } else if (!strcmp(mode, "overflow-store")) { /* plain stores, not memset: 16 bytes past a 32-byte block */
    char *p = malloc(32);
    char *q = malloc(32);
    store_past(p, 32, 48);
    free(q);
    free(p);
  } else if (!strcmp(mode, "underflow")) {  /* a write before the block */
    char *p = malloc(32);
    p[-4] = 1;
    free(p);
  } else if (!strcmp(mode, "uaf")) {        /* use after free: a read and a write */
    char *p = malloc(32);
    free(p);
    sink = read_at(p, 3);
    p[3] = 7;
    char *q = malloc(32);                    /* allocations afterwards, as a real program would */
    free(q);
  } else if (!strcmp(mode, "double-free")) {
    char *p = malloc(32);
    free(p);
    free(p);
  } else if (!strcmp(mode, "bad-free")) {   /* free of a pointer malloc never returned */
    char *p = malloc(32);
    free(p + 8);
  } else if (!strcmp(mode, "realloc")) {   /* realloc of a block already freed */
    char *p = malloc(32);
    free(p);
    p = realloc(p, 64);
    sink = p != NULL;
  } else if (!strcmp(mode, "threads")) {   /* the same overrun in 3 threads */
    pthread_t threads[3];
    for (long i = 0; i < 3; i++) pthread_create(&threads[i], NULL, overrun, (void *)i);
    for (int i = 0; i < 3; i++) pthread_join(threads[i], NULL);
  } else if (!strcmp(mode, "leak")) {       /* 3 blocks leaked, 1 still reachable */
    for (int i = 0; i < 3; i++) { char *p = malloc(100 + i); p[0] = 1; p = NULL; }
    kept = malloc(200);
  } else if (!strcmp(mode, "stack")) {      /* stack buffer overflow (a read) */
    char local[16];
    memset(local, 0, sizeof local);
    sink = read_at(local, 20);
  } else if (!strcmp(mode, "global")) {     /* global buffer overflow (a read) */
    sink = read_at(global_buffer, 20);
  } else if (strcmp(mode, "clean")) {
    fprintf(stderr, "usage: memerr overflow|overflow-store|underflow|uaf|double-free|bad-free|realloc|threads|leak|stack|global|clean\n");
    return 2;
  }
  printf("memerr: %s: reached the end\n", mode);
  return 0;
}
