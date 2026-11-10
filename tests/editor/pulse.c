// A pulse sent and received on a channel of the program's own, for tests/editor.sh: clangd must
// find MsgSendPulse, MsgReceivePulse, struct _pulse and _NTO_SIDE_CHANNEL in the SDP's headers.
// It is also a real program: it exits 0 if the pulse arrives with its code and value.
#include <stdio.h>
#include <sys/neutrino.h>

#define PULSE_CODE (_PULSE_CODE_MINAVAIL + 1)

int main(void) {
    int chid = ChannelCreate(0);
    int coid = ConnectAttach(0, 0, chid, _NTO_SIDE_CHANNEL, 0);
    if (chid == -1 || coid == -1) {
        perror("pulse: channel");
        return 1;
    }
    // A priority of -1 sends the pulse at the sender's own priority.
    if (MsgSendPulse(coid, -1, PULSE_CODE, 42) == -1) {
        perror("pulse: MsgSendPulse");
        return 1;
    }
    struct _pulse pulse;
    if (MsgReceivePulse(chid, &pulse, sizeof pulse, NULL) == -1) {
        perror("pulse: MsgReceivePulse");
        return 1;
    }
    int ok = pulse.code == PULSE_CODE && pulse.value.sival_int == 42;
    printf("pulse: code %d, value %d: %s\n", pulse.code, pulse.value.sival_int, ok ? "ok" : "FAIL");
    ConnectDetach(coid);
    ChannelDestroy(chid);
    return ok ? 0 : 1;
}
