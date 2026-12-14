// shout_server: a QNX message-passing server. A client sends it text, and it replies with the
// text in capitals.
//
// Usage: shout_server [delay]
//   delay  seconds to wait before each reply (default 0), to watch clients block
#include <ctype.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <sys/dispatch.h>
#include <sys/neutrino.h>

#include "shout.h"

// Anything that can arrive on the channel: one of our messages, or a pulse.
union message {
    struct shout_header header;
    struct shout_upper upper;
    struct _pulse pulse;
};

static uint32_t shouts, errors;

// Answers a message with an error: the client's MsgSend() returns -1 with errno set to `error`.
static void reply_error(rcvid_t rcvid, int error) {
    errors++;
    MsgError(rcvid, error);
}

// A pulse carries a code and a value, and gets no reply.
static void handle_pulse(const struct _pulse *pulse) {
    switch (pulse->code) {
    case _PULSE_CODE_DISCONNECT:
        // A client closed its connection, or ended. Free our side of the connection.
        ConnectDetach(pulse->scoid);
        break;
    case SHOUT_PULSE_RESET:
        shouts = 0;
        errors = 0;
        printf("shout_server: counters reset by a pulse\n");
        break;
    default:
        break;  // other kernel pulses, which this server doesn't use
    }
}

int main(int argc, char **argv) {
    const char *name = getenv("SHOUT_NAME");
    if (name == NULL) name = SHOUT_NAME;
    int delay = argc > 1 ? atoi(argv[1]) : 0;
    // Standard output may be a pipe: print each line as soon as it is written.
    setvbuf(stdout, NULL, _IOLBF, 0);

    // Creates a channel and registers the name, so that clients can find it.
    name_attach_t *attach = name_attach(NULL, name, 0);
    if (attach == NULL) {
        perror("shout_server: name_attach");
        return 1;
    }
    printf("shout_server: serving %s\n", name);

    for (;;) {
        union message msg;
        struct _msg_info info;
        // Waits for a message or a pulse. The kernel copies it into msg.
        rcvid_t rcvid = MsgReceive(attach->chid, &msg, sizeof msg, &info);
        if (rcvid == -1) {
            perror("shout_server: MsgReceive");
            return 1;
        }
        // rcvid 0 means a pulse.
        if (rcvid == 0) {
            handle_pulse(&msg.pulse);
            continue;
        }
        switch (msg.header.type) {
        case SHOUT_MSG_UPPER: {
            // info.msglen is how many bytes the client sent.
            if (info.msglen < (ssize_t)sizeof msg.upper) {
                reply_error(rcvid, EBADMSG);
                break;
            }
            msg.upper.text[SHOUT_TEXT_MAX - 1] = '\0';
            if (msg.upper.text[0] == '\0') {
                reply_error(rcvid, EINVAL);  // nothing to shout
                break;
            }
            struct shout_upper_reply reply;
            for (int i = 0; i < SHOUT_TEXT_MAX; i++) {
                reply.text[i] = (char)toupper((unsigned char)msg.upper.text[i]);
            }
            if (delay > 0) sleep((unsigned)delay);
            shouts++;
            // Copies the reply into the client's buffer and unblocks it.
            MsgReply(rcvid, EOK, &reply, sizeof reply);
            break;
        }
        case SHOUT_MSG_STATS: {
            struct shout_stats_reply reply = {.shouts = shouts, .errors = errors};
            MsgReply(rcvid, EOK, &reply, sizeof reply);
            break;
        }
        default:
            reply_error(rcvid, ENOSYS);  // a type this server doesn't know
            break;
        }
    }
}
