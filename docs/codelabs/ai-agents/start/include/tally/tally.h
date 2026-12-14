// tally: keeps a count, minimum, maximum and mean of each sensor's readings.
//
// A reading is a line of text, "name=value", such as "temp=21.5".
#ifndef TALLY_TALLY_H
#define TALLY_TALLY_H

#include <stddef.h>
#include <stdio.h>

struct tally_sensor {
    char *name;  // owned by the tally
    size_t count;
    double min, max, sum;
};

struct tally {
    struct tally_sensor *sensors;
    size_t len, cap;
};

void tally_init(struct tally *t);

// Adds one reading. Returns 0, or -1 if the line isn't a reading (nothing is added).
int tally_add(struct tally *t, const char *line);

// The sensor with that name, or NULL.
const struct tally_sensor *tally_find(const struct tally *t, const char *name);

// Prints one line per sensor, sorted by name.
void tally_print(const struct tally *t, FILE *out);

// Frees everything the tally holds; it is empty again afterwards.
void tally_free(struct tally *t);

#endif
