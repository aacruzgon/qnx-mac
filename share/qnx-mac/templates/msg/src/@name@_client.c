// @name@_client: a client of the @name@ server. It adds each value given (1, 2 and 3 by default) to
// the server's total, asks for the server's counters, and resets the total with a pulse.
//
// Usage: @name@_client [-n name] [value...]
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/dispatch.h>
#include <sys/neutrino.h>

#include "@name@/@name@.h"

int main(int argc, char **argv) {
    const char *name = @NAME_C@_NAME;
    int opt;
    while ((opt = getopt(argc, argv, "n:")) != -1) {
        if (opt == 'n') {
            name = optarg;
        } else {
            fprintf(stderr, "usage: %s [-n name] [value...]\n", argv[0]);
            return 2;
        }
    }

    // Finds the server by name and connects to its channel. The connection id works like a file
    // descriptor for MsgSend() and MsgSendPulse().
    int coid = name_open(name, 0);
    if (coid == -1) {
        fprintf(stderr, "@name@_client: can't reach %s: %s (is @name@ running?)\n", name, strerror(errno));
        return 1;
    }

    static char *defaults[] = {"1", "2", "3"};
    char **values = optind < argc ? argv + optind : defaults;
    int count = optind < argc ? argc - optind : 3;
    for (int i = 0; i < count; i++) {
        struct @name_c@_add add = {.header = {.type = @NAME_C@_MSG_ADD}, .value = atoi(values[i])};
        struct @name_c@_add_reply reply;
        // Blocks until the server replies: the reply lands in `reply`.
        if (MsgSend(coid, &add, sizeof add, &reply, sizeof reply) == -1) {
            fprintf(stderr, "@name@_client: MsgSend: %s\n", strerror(errno));
            return 1;
        }
        printf("added %d: total %lld\n", add.value, (long long)reply.total);
    }

    struct @name_c@_stats stats = {.header = {.type = @NAME_C@_MSG_STATS}};
    struct @name_c@_stats_reply counters;
    if (MsgSend(coid, &stats, sizeof stats, &counters, sizeof counters) == -1) {
        fprintf(stderr, "@name@_client: MsgSend: %s\n", strerror(errno));
        return 1;
    }
    printf("server: total %lld, %u requests, %u resets, %u clients gone\n", (long long)counters.total,
           counters.requests, counters.resets, counters.disconnects);

    // A pulse returns at once: the client doesn't wait for the server to receive it. -1 sends it at
    // this thread's own priority.
    if (MsgSendPulse(coid, -1, @NAME_C@_PULSE_RESET, 0) == -1) {
        fprintf(stderr, "@name@_client: MsgSendPulse: %s\n", strerror(errno));
        return 1;
    }
    printf("sent a reset pulse\n");
    // Closing the connection is what gives the server its _PULSE_CODE_DISCONNECT.
    name_close(coid);
    return 0;
}
