// A program for the serial tests in tests/vm-tests.sh: it opens a serial port on QNX in raw mode and
// reads or writes it, reporting on standard output, as a program using a board would.
//
//   serial-probe read <device> <bytes> <seconds>   prints what it read, up to <bytes>; exits 1 if it
//                                                   got less within <seconds>
//   serial-probe echo <device> <bytes> <seconds>   writes back what it reads, up to <bytes>
//   serial-probe write <device> <text>              writes the text
//   serial-probe flood <device> <bytes>             writes that many bytes, and says how long it took
//   serial-probe count <device> <bytes> <seconds>   counts what it reads, and prints a checksum
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

static int open_port(const char* path) {
    int fd = open(path, O_RDWR | O_NOCTTY);
    if (fd < 0) {
        printf("open %s: %s\n", path, strerror(errno));
        exit(2);
    }
    struct termios t;
    if (tcgetattr(fd, &t) == 0) {
        cfmakeraw(&t);
        t.c_cc[VMIN] = 1;
        t.c_cc[VTIME] = 0;
        if (tcsetattr(fd, TCSANOW, &t) != 0) {
            printf("tcsetattr %s: %s\n", path, strerror(errno));
            exit(2);
        }
    }
    return fd;
}

// Reads up to want bytes within seconds, handing each chunk to sink. Returns the count.
static long read_for(int fd, long want, double seconds, void (*sink)(int, const char*, long)) {
    char buffer[4096];
    long got = 0;
    double end = now() + seconds;
    while (got < want) {
        int wait_ms = (int)((end - now()) * 1000);
        if (wait_ms <= 0) {
            break;
        }
        struct pollfd p = {.fd = fd, .events = POLLIN};
        if (poll(&p, 1, wait_ms) <= 0) {
            continue;
        }
        long room = want - got < (long)sizeof buffer ? want - got : (long)sizeof buffer;
        ssize_t n = read(fd, buffer, (size_t)room);
        if (n <= 0) {
            break;
        }
        sink(fd, buffer, n);
        got += n;
    }
    return got;
}

static unsigned long checksum;

static void to_stdout(int fd, const char* data, long n) {
    (void)fd;
    fwrite(data, 1, (size_t)n, stdout);
}

static void back(int fd, const char* data, long n) {
    for (long done = 0; done < n;) {
        ssize_t w = write(fd, data + done, (size_t)(n - done));
        if (w <= 0) {
            return;
        }
        done += w;
    }
}

static void count(int fd, const char* data, long n) {
    (void)fd;
    for (long i = 0; i < n; ++i) {
        checksum = checksum * 31 + (unsigned char)data[i];
    }
}

int main(int argc, char** argv) {
    if (argc < 4) {
        fprintf(stderr, "usage: serial-probe read|echo|count <device> <bytes> <seconds> | write <device> <text> | flood <device> <bytes>\n");
        return 2;
    }
    const char* mode = argv[1];
    int fd = open_port(argv[2]);
    if (strcmp(mode, "write") == 0) {
        size_t n = strlen(argv[3]);
        back(fd, argv[3], (long)n);
        tcdrain(fd);
        printf("wrote %zu\n", n);
        return 0;
    }
    if (strcmp(mode, "flood") == 0) {
        long n = atol(argv[3]);
        static char block[4096];
        memset(block, 'x', sizeof block);
        double start = now();
        long done = 0;
        while (done < n) {
            long chunk = n - done < (long)sizeof block ? n - done : (long)sizeof block;
            ssize_t w = write(fd, block, (size_t)chunk);
            if (w <= 0) {
                printf("write: %s\n", strerror(errno));
                return 1;
            }
            done += w;
        }
        printf("wrote %ld in %.2fs\n", done, now() - start);
        return 0;
    }
    if (argc < 5) {
        fprintf(stderr, "serial-probe %s: needs <bytes> <seconds>\n", mode);
        return 2;
    }
    long want = atol(argv[3]);
    double seconds = atof(argv[4]);
    long got;
    if (strcmp(mode, "read") == 0) {
        got = read_for(fd, want, seconds, to_stdout);
        fflush(stdout);
    } else if (strcmp(mode, "echo") == 0) {
        got = read_for(fd, want, seconds, back);
        tcdrain(fd);
        printf("echoed %ld\n", got);
    } else if (strcmp(mode, "count") == 0) {
        got = read_for(fd, want, seconds, count);
        printf("got %ld checksum %lu\n", got, checksum);
    } else {
        fprintf(stderr, "serial-probe: unknown mode %s\n", mode);
        return 2;
    }
    return got == want ? 0 : 1;
}
