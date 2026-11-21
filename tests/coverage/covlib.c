/* The shared library of code coverage's test program (tests/coverage.sh, covspike.c). The comments that start
 * with "count:" give the count each line must have after `covspike all`; check-counts.pl reads them. */
#include "covlib.h"

long covlib_sum(int n, int *fives) {
  long total = 0;
  for (int i = 0; i < n; i++) {
    if (i % 5 == 0) {
      (*fives)++; /* count: lib-five 200 */
    } else {
      total += i; /* count: lib-other 800 */
    }
  }
  return total;
}

int covlib_unused(int x) {
  return x * 2; /* count: lib-unused 0 */
}
