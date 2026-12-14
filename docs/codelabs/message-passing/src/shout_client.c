// shout_client: a client of shout_server.
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/dispatch.h>
#include <sys/neutrino.h>

#include "shout.h"

int main(int argc, char **argv) {
    if (argc != 2) {
        fprintf(stderr, "usage: shout_client <text> | -s | -r\n");
        return 2;
    }
    const char *name = getenv("SHOUT_NAME");
    if (name == NULL) name = SHOUT_NAME;

    // Finds the server by name and connects to its channel. coid is the connection's id.
    int coid = name_open(name, 0);
    if (coid == -1) {
        fprintf(stderr, "shout_client: can't find %s: %s\n", name, strerror(errno));
        return 1;
    }

    int status = 0;
    if (strcmp(argv[1], "-s") == 0) {
        struct shout_header msg = {.type = SHOUT_MSG_STATS};
        struct shout_stats_reply reply;
        if (MsgSend(coid, &msg, sizeof msg, &reply, sizeof reply) == -1) {
            fprintf(stderr, "shout_client: MsgSend: %s\n", strerror(errno));
            status = 1;
        } else {
            printf("%u shouts, %u errors\n", (unsigned)reply.shouts, (unsigned)reply.errors);
        }
    } else if (strcmp(argv[1], "-r") == 0) {
        // Returns at once: a pulse doesn't wait for the server. -1: at this thread's priority.
        if (MsgSendPulse(coid, -1, SHOUT_PULSE_RESET, 0) == -1) {
            fprintf(stderr, "shout_client: MsgSendPulse: %s\n", strerror(errno));
            status = 1;
        } else {
            printf("sent a reset pulse\n");
        }
    } else {
        struct shout_upper msg = {.header = {.type = SHOUT_MSG_UPPER}};
        snprintf(msg.text, sizeof msg.text, "%s", argv[1]);
        struct shout_upper_reply reply;
        // Sends the message and waits until the server replies; the reply lands in `reply`.
        if (MsgSend(coid, &msg, sizeof msg, &reply, sizeof reply) == -1) {
            fprintf(stderr, "shout_client: MsgSend: %s\n", strerror(errno));
            status = 1;
        } else {
            printf("%s\n", reply.text);
        }
    }
    name_close(coid);
    return status;
}
