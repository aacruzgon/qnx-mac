// The messages of the @name@ server: what its clients include. A QNX message is a block of bytes
// that MsgSend() copies from the client to the server, which answers with MsgReply() or MsgError().
// Its layout is whatever the two sides agree on: these structures.
#ifndef @NAME_C@_H
#define @NAME_C@_H

#include <stdint.h>
#include <sys/iomsg.h>
#include <sys/neutrino.h>

// The name the server attaches with name_attach(), and clients find with name_open(). It appears
// on QNX as /dev/name/local/@name@.
#define @NAME_C@_NAME "@name@"

// Message types. They start above _IO_MAX: types up to it belong to the I/O messages that the C
// library sends (name_open() sends one, _IO_CONNECT), and a server must not take one for its own.
enum {
    @NAME_C@_MSG_ADD = _IO_MAX + 1,  // add a value to the running total; replies with the total
    @NAME_C@_MSG_STATS,             // replies with the server's counters
};

// A pulse: a small message (a code and a value) that the sender doesn't wait on and that gets no
// reply. Codes from _PULSE_CODE_MINAVAIL to _PULSE_CODE_MAXAVAIL are for programs; the negative
// ones are the kernel's, such as _PULSE_CODE_DISCONNECT.
#define @NAME_C@_PULSE_RESET (_PULSE_CODE_MINAVAIL + 0)  // set the total back to 0

// Every message starts with this header. The subtype is a variant of the type, 0 for every message
// here; a later version of a message can use 1 while the server still answers old clients.
struct @name_c@_header {
    uint16_t type;
    uint16_t subtype;
};

struct @name_c@_add {
    struct @name_c@_header header;  // type @NAME_C@_MSG_ADD
    int32_t value;
};

struct @name_c@_add_reply {
    int64_t total;
};

struct @name_c@_stats {
    struct @name_c@_header header;  // type @NAME_C@_MSG_STATS
};

struct @name_c@_stats_reply {
    int64_t total;         // the running total
    uint32_t requests;     // messages answered, this one included
    uint32_t resets;       // @NAME_C@_PULSE_RESET pulses received
    uint32_t disconnects;  // clients that went away (_PULSE_CODE_DISCONNECT)
    uint32_t reserved;     // keeps the structure the same size on every compiler
};

#endif
