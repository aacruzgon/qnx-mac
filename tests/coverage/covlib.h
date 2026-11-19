/* The shared library of code coverage's test program (tests/coverage.sh, covspike.c). */
#ifndef COVLIB_H
#define COVLIB_H

/* Adds the numbers below n, counting the multiples of 5 apart. */
long covlib_sum(int n, int *fives);

/* Never called: its lines must show as not covered. */
int covlib_unused(int x);

#endif
