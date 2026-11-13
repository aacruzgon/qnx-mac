// @name@: prints statistics of the numbers given, or, with none, which system it runs on.
//
// Usage: @name@ [number...]
#include <stdio.h>
#include <sys/utsname.h>

#include "@name@/@name@.h"

int main(int argc, char **argv) {
    if (argc < 2) {
        struct utsname u;
        if (uname(&u) == -1) {
            perror("@name@: uname");
            return 1;
        }
        printf("Hello from %s %s on %s\n", u.sysname, u.release, u.machine);
        return 0;
    }
    struct @name_c@_stats s;
    @name_c@_stats_init(&s);
    for (int i = 1; i < argc; i++) {
        double x;
        if (!@name_c@_parse(argv[i], &x)) {
            fprintf(stderr, "@name@: not a number: %s\n", argv[i]);
            return 2;
        }
        @name_c@_stats_add(&s, x);
    }
    printf("n=%zu min=%g max=%g mean=%g sd=%g\n", s.count, s.min, s.max, s.mean, @name_c@_stats_stddev(&s));
    return 0;
}
