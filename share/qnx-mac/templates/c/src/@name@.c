// @name@'s library: see include/@name@/@name@.h.
#include "@name@/@name@.h"

#include <errno.h>
#include <math.h>
#include <stdlib.h>

void @name_c@_stats_init(struct @name_c@_stats *s) {
    s->count = 0;
    s->min = s->max = s->mean = s->m2 = 0.0;
}

// Welford's method: the mean and the sum of squares move with each number, which stays accurate
// where summing x and x * x would lose precision.
void @name_c@_stats_add(struct @name_c@_stats *s, double x) {
    s->count++;
    if (s->count == 1 || x < s->min) s->min = x;
    if (s->count == 1 || x > s->max) s->max = x;
    double delta = x - s->mean;
    s->mean += delta / (double)s->count;
    s->m2 += delta * (x - s->mean);
}

double @name_c@_stats_stddev(const struct @name_c@_stats *s) {
    return s->count < 2 ? 0.0 : sqrt(s->m2 / (double)(s->count - 1));
}

int @name_c@_parse(const char *text, double *value) {
    char *end;
    errno = 0;
    double x = strtod(text, &end);
    if (end == text || *end != '\0' || errno == ERANGE || !isfinite(x)) return 0;
    *value = x;
    return 1;
}
