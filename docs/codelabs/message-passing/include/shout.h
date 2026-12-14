// The messages of the shout server, which the server and its clients both include.
#ifndef SHOUT_H
#define SHOUT_H

#include <stdint.h>
#include <sys/iomsg.h>
#include <sys/neutrino.h>

// The name the server registers with name_attach() and clients look up with name_open().
#define SHOUT_NAME "shout"

// The longest text, with its terminating '\0'.
#define SHOUT_TEXT_MAX 64

// Message types. Types up to _IO_MAX belong to QNX's I/O messages (what open(), read() and write()
// send), so ours start above it.
enum {
    SHOUT_MSG_UPPER = _IO_MAX + 1,  // reply with the text in capitals
    SHOUT_MSG_STATS,                // reply with the server's counters
};

// Pulse codes. Programs use _PULSE_CODE_MINAVAIL to _PULSE_CODE_MAXAVAIL; the kernel's are below 0.
#define SHOUT_PULSE_RESET (_PULSE_CODE_MINAVAIL + 0)  // set the counters back to 0

// Every message starts with this header, so that the server can tell what it received.
struct shout_header {
    uint16_t type;
    uint16_t subtype;
};

struct shout_upper {
    struct shout_header header;  // type SHOUT_MSG_UPPER
    char text[SHOUT_TEXT_MAX];
};

struct shout_upper_reply {
    char text[SHOUT_TEXT_MAX];
};

struct shout_stats_reply {
    uint32_t shouts;  // SHOUT_MSG_UPPER messages answered
    uint32_t errors;  // messages answered with an error
};

#endif
