// @name@'s ticker: a periodic timer that wakes a thread with a pulse every period. src/@name@.c
// uses it to run a task at a fixed rate; the test checks its timing.
#ifndef @NAME_C@_H
#define @NAME_C@_H

#include <stdint.h>
#include <time.h>

// The priority the timer's pulses carry, and so the priority the receiving thread runs at while it
// handles a tick. Ordinary threads run at 10. Above them, a tick isn't held up by their work; much
// higher, a long tick handler would hold up the system. Choose it with the rest of the system's
// priorities in mind. (With SIGEV_PULSE_PRIO_INHERIT the thread would run at the process's starting
// priority, which can leave ticks waiting behind other programs.)
#define @NAME_C@_TICK_PRIORITY 20

struct @name_c@_ticker {
    int chid;            // the channel the pulses arrive on
    int coid;            // a connection to it: the timer and @name_c@_stop() send pulses there
    timer_t timer;
    uint64_t period_ns;
};

// What a run measured. A tick is "late" when its pulse arrived more than a period after it was due:
// the thread was kept from running in time.
struct @name_c@_result {
    uint32_t ticks;        // pulses received
    uint32_t late;         // ticks that arrived more than a period late
    int stopped;           // 1 if @name_c@_stop() ended the run
    uint64_t elapsed_ns;   // from arming the timer to the last pulse
    uint64_t max_late_ns;  // the most any tick arrived after it was due
    uint64_t early_ns;     // the most any tick arrived before it was due (it should be 0)
};

// Called for each tick, with its number (from 1) and the time it arrived (CLOCK_MONOTONIC, in ns).
typedef void (*@name_c@_tick_fn)(uint32_t tick, uint64_t now_ns, void *arg);

// Sets up a ticker with a period; nothing ticks until @name_c@_run(). 0, or -1 with errno set.
int @name_c@_open(struct @name_c@_ticker *ticker, uint64_t period_ns);
// Arms the timer and handles its ticks in this thread until `ticks` have arrived (0: no limit) or
// @name_c@_stop() is called, then disarms it. 0, or -1 with errno set.
int @name_c@_run(struct @name_c@_ticker *ticker, uint32_t ticks, @name_c@_tick_fn on_tick, void *arg,
                 struct @name_c@_result *result);
// Ends a run from another thread or a signal handler. 0, or -1 with errno set.
int @name_c@_stop(struct @name_c@_ticker *ticker);
// Frees the timer, the connection and the channel.
void @name_c@_close(struct @name_c@_ticker *ticker);

#endif
