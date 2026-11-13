/* The forward spike (docs/design/forward.md): a QNX program that serves HTTP over TCP and echoes
 * UDP, for reaching it from the Mac through a forward; and a client mode, for reaching a service on
 * the Mac from QNX.
 *
 *   qnx-clang -O1 netserve.c -o netserve -lsocket
 *   netserve serve <tcp port> [<udp port>] [<bind address>]   serves until killed
 *   netserve get <address> <port>                             one request, prints the reply
 */
#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int bound(int type, const char *address, int port) {
  int s = socket(AF_INET, type, 0), one = 1;
  struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(port)};
  inet_pton(AF_INET, address, &a.sin_addr);
  setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
  if (bind(s, (struct sockaddr *)&a, sizeof a) != 0) { perror("bind"); exit(1); }
  if (type == SOCK_STREAM) listen(s, 16);
  return s;
}

static int serve(int tcp_port, int udp_port, const char *address) {
  int t = bound(SOCK_STREAM, address, tcp_port);
  int u = udp_port ? bound(SOCK_DGRAM, address, udp_port) : -1;
  printf("serving tcp %s:%d udp %d\n", address, tcp_port, udp_port);
  fflush(stdout);
  for (unsigned n = 1;; n++) {
    struct pollfd p[2] = {{t, POLLIN, 0}, {u, POLLIN, 0}};
    poll(p, u >= 0 ? 2 : 1, -1);
    if (p[0].revents) {
      int c = accept(t, NULL, NULL);
      char request[2048];
      ssize_t got = read(c, request, sizeof request - 1);
      char body[128], reply[512];
      snprintf(body, sizeof body, "hello from QNX, request %u (%zd bytes)\n", n, got);
      snprintf(reply, sizeof reply, "HTTP/1.0 200 OK\r\nContent-Type: text/plain\r\nContent-Length: %zu\r\n\r\n%s",
               strlen(body), body);
      write(c, reply, strlen(reply));
      close(c);
    }
    if (u >= 0 && p[1].revents) {
      char d[512];
      struct sockaddr_in from;
      socklen_t fl = sizeof from;
      ssize_t got = recvfrom(u, d, sizeof d, 0, (struct sockaddr *)&from, &fl);
      if (got > 0) sendto(u, d, got, 0, (struct sockaddr *)&from, fl);
    }
  }
}

static int get(const char *address, int port) {
  int s = socket(AF_INET, SOCK_STREAM, 0);
  struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(port)};
  inet_pton(AF_INET, address, &a.sin_addr);
  if (connect(s, (struct sockaddr *)&a, sizeof a) != 0) { perror("connect"); return 1; }
  const char *req = "GET / HTTP/1.0\r\nHost: mac\r\n\r\n";
  write(s, req, strlen(req));
  char buf[1024];
  ssize_t got;
  while ((got = read(s, buf, sizeof buf)) > 0) fwrite(buf, 1, got, stdout);
  return 0;
}

int main(int argc, char **argv) {
  if (argc >= 3 && !strcmp(argv[1], "serve"))
    return serve(atoi(argv[2]), argc > 3 ? atoi(argv[3]) : 0, argc > 4 ? argv[4] : "0.0.0.0");
  if (argc == 4 && !strcmp(argv[1], "get")) return get(argv[2], atoi(argv[3]));
  fprintf(stderr, "usage: netserve serve <tcp port> [<udp port>] [<address>] | get <address> <port>\n");
  return 2;
}
