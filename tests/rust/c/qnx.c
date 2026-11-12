/* C code in a Rust crate, built by the cc crate with qnx-clang: it uses QNX's own kernel calls. */
#include <sys/neutrino.h>

int qnx_mac_add(int a, int b) { return a + b; }

/* 1 if a channel can be created and destroyed, which only QNX can do. */
int qnx_mac_channel_works(void) {
    int chid = ChannelCreate(0);
    if (chid == -1) return 0;
    return ChannelDestroy(chid) == 0;
}
