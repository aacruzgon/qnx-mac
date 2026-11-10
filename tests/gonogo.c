// C counterpart of gonogo.cpp: checks what a mismatched C toolchain tends to break on QNX 8.0.
// Prints "gonogo: ok|FAIL <check>" lines and a final "gonogo: PASS|FAILED <program>".
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/neutrino.h>
#include <sys/utsname.h>
#include <unistd.h>

static int failures = 0;

static void report(const char* name, int ok) {
    printf("gonogo: %s %s\n", ok ? "ok" : "FAIL", name);
    if (!ok) {
        ++failures;
    }
}

static int constructed = 0;
__attribute__((constructor)) static void constructor(void) {
    constructed = 1;
}

static _Thread_local int tls_value = 7;
static atomic_int total = 0;

static void* thread_main(void* arg) {
    int add = (int)(intptr_t)arg;
    int fresh = tls_value == 7;  // Each thread must see the initial value.
    tls_value += add;
    atomic_fetch_add(&total, fresh ? tls_value : -1000);
    return NULL;
}

static int check_threads_and_tls(void) {
    pthread_t threads[4];
    tls_value = 100;
    for (int i = 0; i < 4; ++i) {
        if (pthread_create(&threads[i], NULL, thread_main, (void*)(intptr_t)(i + 1)) != 0) {
            return 0;
        }
    }
    for (int i = 0; i < 4; ++i) {
        pthread_join(threads[i], NULL);
    }
    return atomic_load(&total) == 38 && tls_value == 100;
}

static int check_stdio_and_heap(void) {
    char text[64];
    volatile long double third = 1.0L / 3.0L;
    snprintf(text, sizeof text, "%.6Lf %d %s", third, 42, "x");
    char* copy = strdup(text);
    int ok = copy != NULL && strcmp(copy, "0.333333 42 x") == 0;
    free(copy);
    return ok;
}

static int check_math(void) {
    volatile double two = 2.0;
    volatile double zero = 0.0;
    return fabs(sqrt(two) - 1.414213562373095) < 1e-9 && fabs(pow(two, 10.0) - 1024.0) < 1e-9
           && isinf(two / zero) && isnan(zero / zero);
}

struct server_args {
    int channel;
    int ok;
};

static void* server_main(void* arg) {
    struct server_args* server = arg;
    char request[16] = {0};
    int receive_id = MsgReceive(server->channel, request, sizeof request, NULL);
    server->ok = receive_id > 0 && strcmp(request, "ping") == 0;
    MsgReply(receive_id, 0, "pong", 5);
    return NULL;
}

// QNX's native IPC: a client sends a message through the microkernel and blocks for the reply.
static int check_message_passing(void) {
    struct server_args server = {ChannelCreate(0), 0};
    if (server.channel == -1) {
        return 0;
    }
    pthread_t thread;
    pthread_create(&thread, NULL, server_main, &server);
    int client_ok = 0;
    int connection = ConnectAttach(0, 0, server.channel, _NTO_SIDE_CHANNEL, 0);
    if (connection != -1) {
        char reply[16] = {0};
        client_ok = MsgSend(connection, "ping", 5, reply, sizeof reply) == 0 && strcmp(reply, "pong") == 0;
        ConnectDetach(connection);
    }
    pthread_join(thread, NULL);
    ChannelDestroy(server.channel);
    return server.ok && client_ok;
}

int main(int argc, char** argv) {
    (void)argc;
    struct utsname system;
    uname(&system);
    printf("gonogo: start %s on %s %s %s\n", argv[0], system.sysname, system.release, system.machine);

    report("constructors", constructed == 1);
    report("threads-and-tls", check_threads_and_tls());
    report("stdio-and-heap", check_stdio_and_heap());
    report("math", check_math());
    report("message-passing", check_message_passing());

    printf("gonogo: %s %s\n", failures == 0 ? "PASS" : "FAILED", argv[0]);
    return failures == 0 ? 0 : 1;
}
