/* Undefined behaviour that qnx-clang -fsanitize=undefined finds, one kind per mode
 * (tests/target-tests.sh; docs/design/memcheck.md).
 *
 *   qnx-clang -g -O0 -fsanitize=undefined ubcheck.c -o ubcheck                        (runtime mode)
 *   qnx-clang -g -O0 -fsanitize=undefined -fsanitize-trap=all ubcheck.c -o ubcheck    (trap mode)
 *   ubcheck add|shift|null|bounds|divide|align|unsigned|float-divide|object-size|clean
 *
 * unsigned and float-divide need -fsanitize=unsigned-integer-overflow and float-divide-by-zero, which
 * undefined doesn't take in; object-size needs -O1 or more (Clang leaves the check out at -O0).
 */
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct pair { int a, b; };
static int one = 1;

/* The arguments come from the command line, so the compiler can't fold the bug away. */
int main(int argc, char **argv) {
  const char *mode = argc > 1 ? argv[1] : "clean";
  int n = argc > 2 ? atoi(argv[2]) : 1;
  printf("ubcheck: %s\n", mode);
  fflush(stdout);
  volatile int result = 0;
  volatile double quotient = 0;
  int table[4] = {1, 2, 3, 4};
  if (!strcmp(mode, "add")) result = INT_MAX - 1 + n + 1;       /* signed overflow */
  else if (!strcmp(mode, "shift")) result = 1 << (31 + n);      /* shift past the width */
  else if (!strcmp(mode, "null")) { int *volatile p = NULL; result = *p; }
  else if (!strcmp(mode, "bounds")) result = table[3 + n];      /* index out of bounds */
  else if (!strcmp(mode, "divide")) result = 10 / (n - 1);      /* division by zero */
  else if (!strcmp(mode, "align")) { char b[16]; int *p = (int *)(b + n); result = *p; }
  else if (!strcmp(mode, "unsigned")) result = (int)(UINT_MAX + (unsigned)n);   /* unsigned wrap */
  else if (!strcmp(mode, "float-divide")) quotient = 1.0 / (n - 1);           /* a float divided by zero */
  else if (!strcmp(mode, "object-size")) { struct pair *p = (struct pair *)&one; result = p->b; }  /* an int read as a pair */
  else if (strcmp(mode, "clean")) {
    fprintf(stderr, "usage: ubcheck add|shift|null|bounds|divide|align|unsigned|float-divide|object-size|clean\n");
    return 2;
  }
  printf("ubcheck: %s: reached the end (%d %g)\n", mode, result, quotient);
  return 0;
}
