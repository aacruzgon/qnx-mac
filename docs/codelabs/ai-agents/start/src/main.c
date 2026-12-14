// tally: prints the count, minimum, maximum and mean of each sensor's readings.
//
// Usage: tally reading...     where a reading is name=value, such as temp=21.5
//
// A reading that can't be read is reported on standard error and skipped. The exit status is 0, or
// 1 when no reading could be read.
#include <stdio.h>

#include "tally/tally.h"

int main(int argc, char **argv) {
    struct tally t;
    tally_init(&t);
    int skipped = 0;
    for (int i = 1; i < argc; i++) {
        if (tally_add(&t, argv[i]) != 0) {
            fprintf(stderr, "tally: skipped %s: not name=value\n", argv[i]);
            skipped++;
        }
    }
    int status = 0;
    if (t.len == 0) {
        fprintf(stderr, "tally: no readings (%d skipped)\n", skipped);
        status = 1;
    } else {
        tally_print(&t, stdout);
    }
    tally_free(&t);
    return status;
}
