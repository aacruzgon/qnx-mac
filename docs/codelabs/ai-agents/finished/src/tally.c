#include "tally/tally.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

void tally_init(struct tally *t) {
    t->sensors = NULL;
    t->len = 0;
    t->cap = 0;
}

static struct tally_sensor *find(const struct tally *t, const char *name, size_t name_len) {
    for (size_t i = 0; i < t->len; i++) {
        const char *s = t->sensors[i].name;
        if (strlen(s) == name_len && memcmp(s, name, name_len) == 0)
            return &t->sensors[i];
    }
    return NULL;
}

int tally_add(struct tally *t, const char *line) {
    const char *eq = strchr(line, '=');
    // A line without '=', an empty name or an empty value isn't a reading.
    if (eq == NULL || eq == line || eq[1] == '\0')
        return -1;

    char *end;
    double value = strtod(eq + 1, &end);
    if (*end != '\0' || !isfinite(value))
        return -1;

    size_t name_len = (size_t)(eq - line);
    struct tally_sensor *s = find(t, line, name_len);
    if (s == NULL) {
        if (t->len == t->cap) {
            size_t cap = t->cap ? t->cap * 2 : 4;
            struct tally_sensor *grown = realloc(t->sensors, cap * sizeof *grown);
            if (grown == NULL)
                return -1;
            t->sensors = grown;
            t->cap = cap;
        }
        char *name = strndup(line, name_len);
        if (name == NULL)
            return -1;
        s = &t->sensors[t->len++];
        s->name = name;
        s->count = 0;
        s->sum = 0;
    }

    if (s->count == 0 || value < s->min)
        s->min = value;
    if (s->count == 0 || value > s->max)
        s->max = value;
    s->sum += value;
    s->count++;
    return 0;
}

const struct tally_sensor *tally_find(const struct tally *t, const char *name) {
    return find(t, name, strlen(name));
}

static int by_name(const void *a, const void *b) {
    const struct tally_sensor *x = a, *y = b;
    return strcmp(x->name, y->name);
}

void tally_print(const struct tally *t, FILE *out) {
    qsort(t->sensors, t->len, sizeof t->sensors[0], by_name);
    fprintf(out, "%-12s %5s %9s %9s %9s\n", "sensor", "n", "min", "max", "mean");
    for (size_t i = 0; i < t->len; i++) {
        const struct tally_sensor *s = &t->sensors[i];
        fprintf(out, "%-12s %5zu %9.2f %9.2f %9.2f\n", s->name, s->count, s->min, s->max, s->sum / s->count);
    }
}

void tally_free(struct tally *t) {
    for (size_t i = 0; i < t->len; i++)
        free(t->sensors[i].name);
    free(t->sensors);
    tally_init(t);
}
