// What a client of the @name@ server needs: the path it serves, the longest reading it keeps, and
// its devctl() command.
#ifndef @NAME_C@_H
#define @NAME_C@_H

#include <devctl.h>
#include <stdint.h>

// Where the server reads from, and the path it serves the latest reading at, unless told otherwise.
// /dev/ser3 is the port that `qnx-mac vm serial attach` bridges a Mac device to first.
#define @NAME_C@_DEVICE "/dev/ser3"
#define @NAME_C@_PATH "/dev/@name@"

// The longest reading, without its line ending. A longer line is dropped and counted.
#define @NAME_C@_LINE_MAX 255

// What DCMD_@NAME_C@_GET_STATS gives back.
struct @name_c@_stats {
    uint32_t lines;    // readings taken: non-empty lines up to LINE_MAX bytes
    uint32_t dropped;  // lines dropped for being longer than LINE_MAX
    uint64_t bytes;    // bytes read from the device
    uint32_t reopens;  // times a read ended or failed and the device was opened again: a FIFO with
                       // no writer ends at once, so it counts once a second until one comes
    uint32_t reserved; // keeps the structure the same size on every compiler
};

// The command for devctl(): __DIOF, since the data goes from the server to the client.
#define DCMD_@NAME_C@_GET_STATS __DIOF(_DCMD_MISC, 0x01, struct @name_c@_stats)

#endif
