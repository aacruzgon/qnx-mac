// The test of @name@'s library, run on QNX by ctest (through qnx-mac run). It prints one "ok" or
// "not ok" line per check and exits with the number of failures.
//
//   qnx-mac run build/@name@_test
#include <math.h>
#include <stdio.h>

#include "@name@/@name@.h"

static int failures;

static void check(int ok, const char *what) {
    printf("%s - %s\n", ok ? "ok" : "not ok", what);
    if (!ok) failures++;
}

static int near(double a, double b) { return fabs(a - b) < 1e-9; }

int main(void) {
    struct @name_c@_stats s;
    @name_c@_stats_init(&s);
    check(s.count == 0 && @name_c@_stats_stddev(&s) == 0.0, "an empty series");

    @name_c@_stats_add(&s, 4.0);
    check(s.count == 1 && s.min == 4.0 && s.max == 4.0 && s.mean == 4.0, "one number");
    check(@name_c@_stats_stddev(&s) == 0.0, "one number has no spread");

    const double more[] = {2.0, 4.0, 4.0, 5.0, 5.0, 7.0, 9.0};
    for (size_t i = 0; i < sizeof more / sizeof more[0]; i++) @name_c@_stats_add(&s, more[i]);
    check(s.count == 8 && s.min == 2.0 && s.max == 9.0, "count, min and max");
    check(near(s.mean, 5.0), "the mean");
    check(near(@name_c@_stats_stddev(&s), sqrt(32.0 / 7.0)), "the sample standard deviation");

    // Large numbers close together: summing squares would lose them, Welford's method doesn't.
    @name_c@_stats_init(&s);
    for (int i = 0; i < 1000; i++) @name_c@_stats_add(&s, 1e9 + (i % 2));
    check(near(s.mean, 1e9 + 0.5) && fabs(@name_c@_stats_stddev(&s) - 0.50025) < 1e-4, "precision with large numbers");

    double x = 0;
    check(@name_c@_parse("-2.5", &x) && x == -2.5, "a number parses");
    check(@name_c@_parse("1e3", &x) && x == 1000.0, "an exponent parses");
    check(!@name_c@_parse("", &x) && !@name_c@_parse("12abc", &x) && !@name_c@_parse("1e999", &x) &&
              !@name_c@_parse("nan", &x),
          "what isn't a finite number doesn't");

    printf("@name@_test: %d failure%s\n", failures, failures == 1 ? "" : "s");
    return failures;
}
