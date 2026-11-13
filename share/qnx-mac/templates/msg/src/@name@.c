// @name@: a message-passing server. Clients find it by name, send it requests and get replies (see
// @name@_client.c); they can also send it pulses, which need no reply.
//
// Message passing is how QNX programs talk to each other and to the OS itself: a client's
// MsgSend() blocks until the server has received the message with MsgReceive() and answered it with
// MsgReply(). The kernel copies the data straight from one program's buffer to the other's, and
// the server runs at the client's priority while it works on the request.
//
// Usage: @name@ [-n name]
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/dispatch.h>
#include <sys/neutrino.h>

#include "@name@/@name@.h"

// Everything the server can receive: its own messages, a pulse, or the header of anything else.
union message {
    struct @name_c@_header header;
    struct @name_c@_add add;
    struct @name_c@_stats stats;
    struct _pulse pulse;
};

static int64_t total;
static uint32_t requests, resets, disconnects;

static void handle_pulse(const struct _pulse *pulse) {
    switch (pulse->code) {
    case @NAME_C@_PULSE_RESET:
        total = 0;
        resets++;
        break;
    case _PULSE_CODE_DISCONNECT:
        // A client closed its last connection to the server (name_close(), or it ended). The server
        // side of the connection stays until it is detached: without this, every client that went
        // away would leave one behind.
        ConnectDetach(pulse->scoid);
        disconnects++;
        break;
    case _PULSE_CODE_UNBLOCK:
        // A client blocked in MsgSend() was signalled or timed out. The kernel waits for the server
        // to reply before it lets such a client go, so that a reply is never lost; this server
        // replies to every message at once, so there is nothing left to answer.
        break;
    default:
        break;  // other kernel pulses, which this server doesn't use
    }
}

int main(int argc, char **argv) {
    const char *name = @NAME_C@_NAME;
    int opt;
    while ((opt = getopt(argc, argv, "n:")) != -1) {
        if (opt == 'n') {
            name = optarg;
        } else {
            fprintf(stderr, "usage: %s [-n name]\n", argv[0]);
            return 2;
        }
    }

    // Creates a channel and puts the name in the path space, under /dev/name/local. The channel
    // asks the kernel for the pulses handled above: _PULSE_CODE_DISCONNECT and _PULSE_CODE_UNBLOCK.
    // A public channel, which other programs can find, needs root or the
    // PROCMGR_AID_PUBLIC_CHANNEL ability.
    name_attach_t *attach = name_attach(NULL, name, 0);
    if (attach == NULL) {
        perror("@name@: name_attach");
        return 1;
    }
    printf("@name@: serving %s\n", name);
    fflush(stdout);

    for (;;) {
        union message msg;
        struct _msg_info info;
        // Blocks until a message or a pulse arrives. rcvid identifies the client to reply to; 0
        // means a pulse, which gets no reply.
        rcvid_t rcvid = MsgReceive(attach->chid, &msg, sizeof msg, &info);
        if (rcvid == -1) {
            perror("@name@: MsgReceive");
            return 1;
        }
        if (rcvid == 0) {
            handle_pulse(&msg.pulse);
            continue;
        }
        if (info.msglen < (ssize_t)sizeof msg.header) {
            MsgError(rcvid, EBADMSG);
            continue;
        }
        // name_open() sends _IO_CONNECT first: accepting it is what lets the client connect. Any
        // other I/O message (a read() or write() someone tried on the name) isn't for this server.
        if (msg.header.type == _IO_CONNECT) {
            MsgReply(rcvid, EOK, NULL, 0);
            continue;
        }
        if (msg.header.type <= _IO_MAX) {
            MsgError(rcvid, ENOSYS);
            continue;
        }
        if (msg.header.subtype != 0) {
            MsgError(rcvid, EINVAL);  // a version of the message this server doesn't know
            continue;
        }
        switch (msg.header.type) {
        case @NAME_C@_MSG_ADD: {
            if (info.msglen < (ssize_t)sizeof msg.add) {
                MsgError(rcvid, EBADMSG);
                break;
            }
            total += msg.add.value;
            requests++;
            struct @name_c@_add_reply reply = {.total = total};
            MsgReply(rcvid, EOK, &reply, sizeof reply);
            break;
        }
        case @NAME_C@_MSG_STATS: {
            requests++;
            struct @name_c@_stats_reply reply = {
                .total = total, .requests = requests, .resets = resets, .disconnects = disconnects};
            MsgReply(rcvid, EOK, &reply, sizeof reply);
            break;
        }
        default:
            // MsgError() makes the client's MsgSend() fail with this errno.
            MsgError(rcvid, ENOSYS);
            break;
        }
    }
}
