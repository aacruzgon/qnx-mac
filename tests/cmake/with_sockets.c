// Calls the socket API without linking libsocket by name, as a project written for Linux does.
#include <sys/socket.h>
int main(void) { return socket(AF_INET, SOCK_STREAM, 0) < 0; }
