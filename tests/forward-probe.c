// A TCP server for tests/vm-tests.sh to reach from the Mac through qnx-mac vm forward. Each
// connection has a thread of its own, so that many can be open at once:
//   - an HTTP request gets "hello from QNX, request <n>" (GET /sleep/<ms> answers after that long,
//     to hold connections open together);
//   - a connection whose first line is "ECHO" gets each later line back as "echo: <line>" until it
//     closes: a long-lived connection, as a WebSocket is.
// It serves until <seconds> have passed, then exits 0.
// Usage: forward-probe serve <port> <bind address> <seconds>
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static atomic_uint requests;

static void send_all(int connection, const char* text, size_t length) {
    while (length > 0) {
        ssize_t sent = send(connection, text, length, 0);
        if (sent <= 0) {
            return;
        }
        text += sent;
        length -= (size_t)sent;
    }
}

// Reads one line, without its \n (and \r). Returns its length, or -1 at the end of the connection.
static ssize_t read_line(int connection, char* line, size_t size) {
    size_t used = 0;
    for (;;) {
        char c;
        ssize_t got = recv(connection, &c, 1, 0);
        if (got <= 0) {
            return used > 0 ? (ssize_t)used : -1;
        }
        if (c == '\n') {
            break;
        }
        if (c != '\r' && used + 1 < size) {
            line[used++] = c;
        }
    }
    line[used] = '\0';
    return (ssize_t)used;
}

static void* serve_connection(void* arg) {
    int connection = (int)(intptr_t)arg;
    char line[1024];
    if (read_line(connection, line, sizeof line) < 0) {
        close(connection);
        return NULL;
    }
    if (strcmp(line, "ECHO") == 0) {
        char reply[1100];
        while (read_line(connection, line, sizeof line) >= 0) {
            int length = snprintf(reply, sizeof reply, "echo: %s\n", line);
            send_all(connection, reply, (size_t)length);
        }
        close(connection);
        return NULL;
    }
    unsigned sleep_ms = 0;
    sscanf(line, "GET /sleep/%u", &sleep_ms);
    // The rest of the request's head, up to its empty line.
    ssize_t got;
    while ((got = read_line(connection, line, sizeof line)) > 0) {
    }
    if (sleep_ms > 0) {
        struct timespec pause = {.tv_sec = sleep_ms / 1000, .tv_nsec = (long)(sleep_ms % 1000) * 1000000L};
        nanosleep(&pause, NULL);
    }
    char body[128], reply[512];
    snprintf(body, sizeof body, "hello from QNX, request %u\n", atomic_fetch_add(&requests, 1) + 1);
    int length = snprintf(reply, sizeof reply,
                          "HTTP/1.0 200 OK\r\nContent-Type: text/plain\r\nContent-Length: %zu\r\n\r\n%s", strlen(body), body);
    send_all(connection, reply, (size_t)length);
    close(connection);
    return NULL;
}

static void* stop_later(void* arg) {
    sleep((unsigned)(uintptr_t)arg);
    printf("forward-probe: done after %u requests\n", atomic_load(&requests));
    fflush(stdout);
    _exit(0);
}

int main(int argc, char** argv) {
    if (argc != 5 || strcmp(argv[1], "serve") != 0) {
        fprintf(stderr, "usage: forward-probe serve <port> <bind address> <seconds>\n");
        return 2;
    }
    int listener = socket(AF_INET, SOCK_STREAM, 0), one = 1;
    struct sockaddr_in address = {.sin_len = sizeof address, .sin_family = AF_INET, .sin_port = htons((uint16_t)atoi(argv[2]))};
    if (listener < 0 || inet_pton(AF_INET, argv[3], &address.sin_addr) != 1) {
        fprintf(stderr, "forward-probe: bad address %s\n", argv[3]);
        return 1;
    }
    setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    if (bind(listener, (struct sockaddr*)&address, sizeof address) != 0 || listen(listener, 128) != 0) {
        fprintf(stderr, "forward-probe: can't listen on %s:%s: %s\n", argv[3], argv[2], strerror(errno));
        return 1;
    }
    pthread_t stopper;
    pthread_create(&stopper, NULL, stop_later, (void*)(uintptr_t)atoi(argv[4]));
    printf("forward-probe: listening on %s:%s\n", argv[3], argv[2]);
    fflush(stdout);
    for (;;) {
        int connection = accept(listener, NULL, NULL);
        if (connection < 0) {
            continue;
        }
        pthread_t thread;
        if (pthread_create(&thread, NULL, serve_connection, (void*)(intptr_t)connection) == 0) {
            pthread_detach(thread);
        } else {
            close(connection);
        }
    }
}
