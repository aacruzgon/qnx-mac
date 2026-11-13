// What a client of the @name@ resource manager needs: the device's default path and its devctl()
// commands, with the data they carry.
#ifndef @NAME_C@_H
#define @NAME_C@_H

#include <devctl.h>
#include <stdint.h>

#define @NAME_C@_PATH "/dev/@name@"

// The most the device holds; a longer write fails with EFBIG.
#define @NAME_C@_CAPACITY 4096

// What DCMD_@NAME_C@_GET_STATS gives back.
struct @name_c@_stats {
    uint32_t reads;   // read() calls that returned data
    uint32_t writes;  // write() calls that changed what the device holds
    uint32_t bytes;   // bytes the device holds now
};

// The devctl() commands. A command number says which way its data goes: __DIOF from the device to
// the client, __DIOT from the client to the device, __DIOTF both ways, __DION no data. It also holds
// a class, _DCMD_MISC here (the class for devices like this one, which belong to no standard class),
// a number within the class, and the size of the data.
// GET_STATS needs a buffer of at least sizeof(struct @name_c@_stats) (else EINVAL); RESET needs
// the device open for writing (else EBADF).
#define DCMD_@NAME_C@_GET_STATS __DIOF(_DCMD_MISC, 0x01, struct @name_c@_stats)
#define DCMD_@NAME_C@_RESET     __DION(_DCMD_MISC, 0x02)

#endif
