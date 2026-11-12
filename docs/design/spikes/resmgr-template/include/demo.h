// What a client of the demo resource manager needs: its default path and its devctl commands.
#ifndef DEMO_H
#define DEMO_H

#include <devctl.h>
#include <stdint.h>

#define DEMO_PATH "/dev/demo"

// What DCMD_DEMO_GET_STATS gives back.
struct demo_stats {
    uint32_t reads;   // read() calls that returned data
    uint32_t writes;  // write() calls
    uint32_t bytes;   // bytes the device holds now
};

// Commands for devctl(). The direction says which way data goes: from the device (__DIOF), to it
// (__DIOT), or none (__DION). _DCMD_MISC is the class QNX sets aside for drivers of this kind.
#define DCMD_DEMO_GET_STATS __DIOF(_DCMD_MISC, 0x01, struct demo_stats)
#define DCMD_DEMO_RESET __DION(_DCMD_MISC, 0x02)

#endif
