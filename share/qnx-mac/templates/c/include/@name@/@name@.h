// @name@'s library: running statistics over a series of numbers, kept without storing the numbers.
#ifndef @NAME_C@_H
#define @NAME_C@_H

#include <stddef.h>

struct @name_c@_stats {
    size_t count;
    double min, max, mean;
    double m2;  // the sum of squared differences from the mean, for the standard deviation
};

// Starts an empty series.
void @name_c@_stats_init(struct @name_c@_stats *s);
// Adds a number to the series.
void @name_c@_stats_add(struct @name_c@_stats *s, double x);
// The series' sample standard deviation: 0 with fewer than two numbers.
double @name_c@_stats_stddev(const struct @name_c@_stats *s);
// Reads a whole string as a number: 1 on success, 0 if it isn't one ("", "12abc", "1e999").
int @name_c@_parse(const char *text, double *value);

#endif
