// The test of tally's library, run on QNX by ctest (through qnx-mac run). It prints one "ok" or
// "not ok" line per check and exits with the number of failures.
#include <stdio.h>

#include "tally/tally.h"

static int failures;

static void check(int ok, const char *what) {
    printf("%s - %s\n", ok ? "ok" : "not ok", what);
    if (!ok)
        failures++;
}

int main(void) {
    struct tally t;
    tally_init(&t);

    check(tally_add(&t, "temp=21.5") == 0, "a reading is added");
    check(tally_add(&t, "temp=19") == 0 && tally_add(&t, "temp=23.5") == 0, "two more of the same sensor");
    check(tally_add(&t, "pressure=101.3") == 0, "a second sensor");

    const struct tally_sensor *temp = tally_find(&t, "temp");
    check(temp != NULL && temp->count == 3, "temp has three readings");
    check(temp != NULL && temp->min == 19 && temp->max == 23.5 && temp->sum == 64, "temp's min, max and sum");
    check(tally_find(&t, "tem") == NULL && tally_find(&t, "humidity") == NULL, "unknown names aren't found");

    check(tally_add(&t, "humidity") == -1 && tally_add(&t, "") == -1, "a line without '=' is refused");
    check(tally_add(&t, "=4") == -1, "an empty name is refused");
    check(tally_add(&t, "temp=") == -1, "an empty value is refused");
    check(tally_add(&t, "temp=warm") == -1 && tally_add(&t, "temp=12x") == -1, "a value that isn't a number is refused");
    check(tally_add(&t, "temp=inf") == -1, "an infinite value is refused");
    check(t.len == 2 && tally_find(&t, "temp")->count == 3, "refused readings change nothing");

    tally_free(&t);
    check(t.len == 0 && t.sensors == NULL, "tally_free empties the tally");

    printf("tally_test: %d failure%s\n", failures, failures == 1 ? "" : "s");
    return failures;
}
