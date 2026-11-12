/* The trace spike's program (docs/design/trace.md): threads at three FIFO priorities, a mutex the
 * lowest one holds while the highest one wants it (so priority inheritance shows), a server thread
 * that receives messages and timer pulses on a channel, a client that sends to it, and user events
 * marking each phase. It runs for about a second and a half.
 *
 *   qnx-clang -g -O1 tracedemo.c -o tracedemo
 */
#include <errno.h>
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/neutrino.h>
#include <sys/trace.h>

#define PULSE_TICK (_PULSE_CODE_MINAVAIL + 1)
#define PULSE_QUIT (_PULSE_CODE_MINAVAIL + 2)

static pthread_mutex_t lock;
static int chid;
static volatile unsigned long sink;

static void spin(long ms) {
  struct timespec start, now;
  clock_gettime(CLOCK_MONOTONIC, &start);
  do {
    for (int i = 0; i < 10000; i++) sink += (unsigned long)i;
    clock_gettime(CLOCK_MONOTONIC, &now);
  } while ((now.tv_sec - start.tv_sec) * 1000 + (now.tv_nsec - start.tv_nsec) / 1000000 < ms);
}

static void nap(long ms) {
  struct timespec t = {ms / 1000, (ms % 1000) * 1000000};
  nanosleep(&t, NULL);
}

static void set_self(const char *name, int priority) {
  struct sched_param p = {.sched_priority = priority};
  int e = pthread_setschedparam(pthread_self(), SCHED_FIFO, &p);
  if (e != 0) fprintf(stderr, "%s: pthread_setschedparam: %s\n", name, strerror(e));
  pthread_setname_np(pthread_self(), name);
}

/* Priority 10: takes the mutex and holds it while it computes for 200 ms. */
static void *low(void *arg) {
  (void)arg;
  set_self("low-10", 10);
  pthread_mutex_lock(&lock);
  trace_logf(1, "low: holding the mutex");
  spin(200);
  trace_logf(2, "low: releasing the mutex");
  pthread_mutex_unlock(&lock);
  return NULL;
}

/* Priority 30: wants the mutex 50 ms after low took it, and blocks on it. */
static void *high(void *arg) {
  (void)arg;
  set_self("high-30", 30);
  nap(50);
  trace_logf(3, "high: wants the mutex");
  pthread_mutex_lock(&lock);
  trace_logf(4, "high: got the mutex");
  pthread_mutex_unlock(&lock);
  return NULL;
}

/* Priority 20: computes for 100 ms meanwhile; with inheritance, low runs ahead of it. */
static void *medium(void *arg) {
  (void)arg;
  set_self("medium-20", 20);
  nap(60);
  trace_logf(5, "medium: computing");
  spin(100);
  return NULL;
}

/* Priority 25: receives messages and pulses on the channel, replies to each message. */
static void *server(void *arg) {
  (void)arg;
  set_self("server-25", 25);
  int ticks = 0, messages = 0;
  for (;;) {
    union {
      struct _pulse pulse;
      int value;
    } msg;
    int rcvid = MsgReceive(chid, &msg, sizeof msg, NULL);
    if (rcvid < 0) {
      perror("MsgReceive");
      return NULL;
    }
    if (rcvid == 0) {
      if (msg.pulse.code == PULSE_QUIT) break;
      if (msg.pulse.code == PULSE_TICK) ticks++;
      continue;
    }
    messages++;
    int answer = msg.value * 2;
    MsgReply(rcvid, EOK, &answer, sizeof answer);
  }
  printf("server: %d messages, %d timer pulses\n", messages, ticks);
  return NULL;
}

/* Priority 15: sends ten messages, 20 ms apart. */
static void *client(void *arg) {
  (void)arg;
  set_self("client-15", 15);
  int coid = ConnectAttach(0, 0, chid, _NTO_SIDE_CHANNEL, 0);
  if (coid < 0) {
    perror("ConnectAttach");
    return NULL;
  }
  for (int i = 0; i < 10; i++) {
    int answer = 0;
    trace_logi(6, (unsigned)i, 0);
    if (MsgSend(coid, &i, sizeof i, &answer, sizeof answer) < 0) perror("MsgSend");
    nap(20);
  }
  ConnectDetach(coid);
  return NULL;
}

int main(void) {
  pthread_mutexattr_t ma;
  pthread_mutexattr_init(&ma);
  pthread_mutexattr_setprotocol(&ma, PTHREAD_PRIO_INHERIT);
  pthread_mutex_init(&lock, &ma);
  chid = ChannelCreate(0);
  if (chid < 0) {
    perror("ChannelCreate");
    return 1;
  }
  set_self("main-40", 40);
  trace_logf(0, "tracedemo: start");

  /* A periodic timer that sends a pulse to the channel every 10 ms. */
  int self = ConnectAttach(0, 0, chid, _NTO_SIDE_CHANNEL, 0);
  struct sigevent ev;
  SIGEV_PULSE_INIT(&ev, self, SIGEV_PULSE_PRIO_INHERIT, PULSE_TICK, 0);
  timer_t timer;
  if (timer_create(CLOCK_MONOTONIC, &ev, &timer) != 0) perror("timer_create");
  struct itimerspec period = {{0, 10000000}, {0, 10000000}};
  timer_settime(timer, 0, &period, NULL);

  pthread_t t[5];
  pthread_create(&t[0], NULL, server, NULL);
  pthread_create(&t[1], NULL, low, NULL);
  nap(10); /* low takes the mutex first */
  pthread_create(&t[2], NULL, high, NULL);
  pthread_create(&t[3], NULL, medium, NULL);
  pthread_create(&t[4], NULL, client, NULL);
  for (int i = 1; i < 5; i++) pthread_join(t[i], NULL);

  timer_delete(timer);
  MsgSendPulse(self, -1, PULSE_QUIT, 0);
  pthread_join(t[0], NULL);
  trace_logf(7, "tracedemo: end");
  printf("tracedemo: done\n");
  return 0;
}
