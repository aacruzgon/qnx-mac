// memo_client: leaves a memo with write() and reads it back with read(), as any program uses a
// file. Nothing in it is special to QNX.
//
// Usage: memo_client <text> [path]
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#include "memo.h"

int main(int argc, char **argv) {
    if (argc < 2 || argc > 3) {
        fprintf(stderr, "usage: memo_client <text> [path]\n");
        return 2;
    }
    const char *path = argc > 2 ? argv[2] : MEMO_PATH;

    int fd = open(path, O_WRONLY);
    if (fd == -1) {
        fprintf(stderr, "memo_client: %s: %s\n", path, strerror(errno));
        return 1;
    }
    char text[MEMO_MAX];
    snprintf(text, sizeof text, "%s\n", argv[1]);
    ssize_t n = write(fd, text, strlen(text));
    if (n == -1) {
        fprintf(stderr, "memo_client: write: %s\n", strerror(errno));
        return 1;
    }
    printf("wrote %zd bytes\n", n);
    close(fd);

    fd = open(path, O_RDONLY);
    if (fd == -1) {
        fprintf(stderr, "memo_client: %s: %s\n", path, strerror(errno));
        return 1;
    }
    char memo[MEMO_MAX + 1];
    n = read(fd, memo, MEMO_MAX);
    if (n == -1) {
        fprintf(stderr, "memo_client: read: %s\n", strerror(errno));
        return 1;
    }
    memo[n] = '\0';
    printf("read back: %s", memo);
    close(fd);
    return 0;
}
