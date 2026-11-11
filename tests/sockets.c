// Checks what a program can do with the network under `qnx-mac run`: sockets work on the loopback
// interface, and the VM's network stays closed, so a program can't reach the Mac or the internet.
// Prints "sockets: ok|FAIL <check>" lines and a final "sockets: PASS|FAILED".
// Usage: sockets [<port of a listener on the Mac>]
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int failures = 0;

static void report(const char* name, int ok, const char* detail) {
    printf("sockets: %s %s%s%s\n", ok ? "ok" : "FAIL", name, detail ? ": " : "", detail ? detail : "");
    if (!ok) {
        ++failures;
    }
}

static void loopback_address(struct sockaddr_in* address, uint16_t port) {
    memset(address, 0, sizeof *address);
    address->sin_len = sizeof *address;
    address->sin_family = AF_INET;
    address->sin_port = htons(port);
    address->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
}

// Accepts one connection on the listening socket and sends back what arrives, upper-cased.
static void* echo_server(void* arg) {
    int listener = (int)(intptr_t)arg;
    int connection = accept(listener, NULL, NULL);
    if (connection < 0) {
        return NULL;
    }
    char text[64];
    ssize_t got = recv(connection, text, sizeof text, 0);
    for (ssize_t i = 0; i < got; ++i) {
        if (text[i] >= 'a' && text[i] <= 'z') {
            text[i] -= 'a' - 'A';
        }
    }
    if (got > 0) {
        send(connection, text, (size_t)got, 0);
    }
    close(connection);
    return NULL;
}

static void check_tcp_loopback(void) {
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    report("socket(AF_INET, SOCK_STREAM)", listener >= 0, listener < 0 ? strerror(errno) : NULL);
    if (listener < 0) {
        return;
    }
    struct sockaddr_in address;
    socklen_t size = sizeof address;
    loopback_address(&address, 0);
    int ok = bind(listener, (struct sockaddr*)&address, sizeof address) == 0 && listen(listener, 1) == 0 &&
             getsockname(listener, (struct sockaddr*)&address, &size) == 0;
    report("TCP bind and listen on 127.0.0.1", ok, ok ? NULL : strerror(errno));
    if (!ok) {
        close(listener);
        return;
    }

    pthread_t server;
    pthread_create(&server, NULL, echo_server, (void*)(intptr_t)listener);
    int client = socket(AF_INET, SOCK_STREAM, 0);
    char reply[64] = "";
    ssize_t got = -1;
    if (connect(client, (struct sockaddr*)&address, sizeof address) == 0 && send(client, "hello", 5, 0) == 5) {
        got = recv(client, reply, sizeof reply - 1, 0);
    }
    report("TCP send and receive over 127.0.0.1", got == 5 && memcmp(reply, "HELLO", 5) == 0,
           got == 5 ? NULL : strerror(errno));
    close(client);
    pthread_join(server, NULL);
    close(listener);
}

static void check_udp_loopback(void) {
    int receiver = socket(AF_INET, SOCK_DGRAM, 0);
    int sender = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in address;
    socklen_t size = sizeof address;
    loopback_address(&address, 0);
    char text[16] = "";
    ssize_t got = -1;
    if (receiver >= 0 && sender >= 0 && bind(receiver, (struct sockaddr*)&address, sizeof address) == 0 &&
        getsockname(receiver, (struct sockaddr*)&address, &size) == 0 &&
        sendto(sender, "ping", 4, 0, (struct sockaddr*)&address, sizeof address) == 4) {
        got = recvfrom(receiver, text, sizeof text, 0, NULL, NULL);
    }
    report("UDP over 127.0.0.1", got == 4 && memcmp(text, "ping", 4) == 0, got == 4 ? NULL : strerror(errno));
    close(sender);
    close(receiver);
}

// Connects without blocking for long. Returns 1 if the connection was made.
static int reaches(const char* host, uint16_t port) {
    struct sockaddr_in address;
    memset(&address, 0, sizeof address);
    address.sin_len = sizeof address;
    address.sin_family = AF_INET;
    address.sin_port = htons(port);
    inet_pton(AF_INET, host, &address.sin_addr);
    int s = socket(AF_INET, SOCK_STREAM, 0);
    if (s < 0) {
        return 0;
    }
    fcntl(s, F_SETFL, O_NONBLOCK);
    int connected = connect(s, (struct sockaddr*)&address, sizeof address) == 0;
    if (!connected && errno == EINPROGRESS) {
        struct pollfd item = {.fd = s, .events = POLLOUT};
        if (poll(&item, 1, 3000) == 1) {
            int error = 1;
            socklen_t size = sizeof error;
            getsockopt(s, SOL_SOCKET, SO_ERROR, &error, &size);
            connected = error == 0;
        }
    }
    close(s);
    return connected;
}

// The network comes up in the background (DHCP from QEMU) while QNX boots. Without an address on
// the virtual network card, a connection would fail for that reason alone and prove nothing, so the
// checks below wait for one first.
static int wait_for_address(void) {
    for (int i = 0; i < 40; ++i) {
        struct ifaddrs* list;
        if (getifaddrs(&list) == 0) {
            for (struct ifaddrs* item = list; item != NULL; item = item->ifa_next) {
                if (item->ifa_addr != NULL && item->ifa_addr->sa_family == AF_INET &&
                    strcmp(item->ifa_name, "vtnet0") == 0) {
                    char text[32];
                    inet_ntop(AF_INET, &((struct sockaddr_in*)item->ifa_addr)->sin_addr, text, sizeof text);
                    printf("sockets: vtnet0 is %s\n", text);
                    freeifaddrs(list);
                    return 1;
                }
            }
            freeifaddrs(list);
        }
        usleep(250000);
    }
    return 0;
}

int main(int argc, char** argv) {
    check_tcp_loopback();
    check_udp_loopback();
    report("the network card got an address", wait_for_address(), NULL);
    if (argc > 1) {
        // 10.0.2.2 is the Mac as QEMU's user network shows it; restrict=on must hide it.
        report("can't reach a listener on the Mac", !reaches("10.0.2.2", (uint16_t)atoi(argv[1])), NULL);
    }
    report("can't reach the internet", !reaches("1.1.1.1", 53), NULL);
    printf("sockets: %s\n", failures == 0 ? "PASS" : "FAILED");
    return failures == 0 ? 0 : 1;
}
