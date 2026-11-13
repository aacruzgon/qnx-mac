// The ticker: a POSIX timer whose expirations arrive as pulses on a channel.
//
// A thread could sleep in a loop (clock_nanosleep()), but a timer that sends pulses keeps its rate
// however long the work of a tick takes, and its pulses arrive on a channel like any other message:
// one MsgReceivePulse() loop can wait for ticks, a stop request, and pulses from other programs.
#include <errno.h>
#include <string.h>
#include <sys/neutrino.h>
#include <sys/siginfo.h>

#include "@name@/@name@.h"

// The pulse codes, from the range left to programs.
#define CODE_TICK (_PULSE_CODE_MINAVAIL + 0)
#define CODE_STOP (_PULSE_CODE_MINAVAIL + 1)

static uint64_t now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec;
}

int @name_c@_open(struct @name_c@_ticker *ticker, uint64_t period_ns) {
    memset(ticker, 0, sizeof *ticker);
    ticker->period_ns = period_ns;
    // A private channel: only this process sends to it.
    ticker->chid = ChannelCreate(_NTO_CHF_PRIVATE);
    if (ticker->chid == -1) return -1;
    // _NTO_SIDE_CHANNEL keeps the connection id out of the range file descriptors use.
    ticker->coid = ConnectAttach(0, 0, ticker->chid, _NTO_SIDE_CHANNEL, 0);
    if (ticker->coid == -1) {
        ChannelDestroy(ticker->chid);
        return -1;
    }
    // The event the timer delivers at each expiration: a pulse with the tick code, sent on the
    // connection, at an explicit priority (see @NAME_C@_TICK_PRIORITY).
    struct sigevent event;
    SIGEV_PULSE_INIT(&event, ticker->coid, @NAME_C@_TICK_PRIORITY, CODE_TICK, 0);
    // CLOCK_MONOTONIC: setting the date doesn't move the ticks.
    if (timer_create(CLOCK_MONOTONIC, &event, &ticker->timer) == -1) {
        int e = errno;
        ConnectDetach(ticker->coid);
        ChannelDestroy(ticker->chid);
        errno = e;
        return -1;
    }
    return 0;
}

int @name_c@_run(struct @name_c@_ticker *ticker, uint32_t ticks, @name_c@_tick_fn on_tick, void *arg,
                 struct @name_c@_result *result) {
    memset(result, 0, sizeof *result);
    struct itimerspec spec = {
        .it_value = {(time_t)(ticker->period_ns / 1000000000u), (long)(ticker->period_ns % 1000000000u)},
    };
    spec.it_interval = spec.it_value;  // first expiration one period from now, then every period
    uint64_t start = now_ns();
    if (timer_settime(ticker->timer, 0, &spec, NULL) == -1) return -1;

    int status = 0;
    while (ticks == 0 || result->ticks < ticks) {
        struct _pulse pulse;
        // Waits for a pulse only; a message sent to the channel would get an error.
        if (MsgReceivePulse(ticker->chid, &pulse, sizeof pulse, NULL) == -1) {
            if (errno == EINTR) continue;  // a signal: @name_c@_stop() is how a run ends
            status = -1;
            break;
        }
        if (pulse.code == CODE_STOP) {
            result->stopped = 1;
            break;
        }
        if (pulse.code != CODE_TICK) continue;

        uint64_t now = now_ns();
        result->ticks++;
        uint64_t due = start + (uint64_t)result->ticks * ticker->period_ns;
        if (now >= due) {
            uint64_t late = now - due;
            if (late > result->max_late_ns) result->max_late_ns = late;
            if (late > ticker->period_ns) result->late++;
        } else if (due - now > result->early_ns) {
            result->early_ns = due - now;
        }
        result->elapsed_ns = now - start;
        if (on_tick != NULL) on_tick(result->ticks, now, arg);
    }

    // Disarm. Pulses already sent stay queued on the channel until it is destroyed; the kernel
    // queues pulses rather than dropping them, so a tick handled late is still handled.
    struct itimerspec off;
    memset(&off, 0, sizeof off);
    int e = errno;
    timer_settime(ticker->timer, 0, &off, NULL);
    errno = e;
    return status;
}

int @name_c@_stop(struct @name_c@_ticker *ticker) {
    // MsgSendPulse() may be called from a signal handler. -1: at the caller's priority.
    return MsgSendPulse(ticker->coid, -1, CODE_STOP, 0);
}

void @name_c@_close(struct @name_c@_ticker *ticker) {
    timer_delete(ticker->timer);
    ConnectDetach(ticker->coid);
    ChannelDestroy(ticker->chid);
}
