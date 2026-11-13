// @name@: reads a sensor's lines from a serial port and serves the latest one at /dev/@name@.
//
// Many sensors and boards print one reading per line ("t=21.5", "42,17,-3", a line of JSON). This
// server knows nothing about what a line means: it keeps the last complete line, and any program on
// QNX gets it with an ordinary open() and read(), or `cat /dev/@name@`. Parsing the reading, keeping
// a history, or serving more than one value are the places to make it yours.
//
// Two threads share the work:
//   - the reader thread reads the port, splits what arrives into lines, and keeps the latest;
//   - the main thread is a resource manager (see the resmgr template): it answers clients' open(),
//     read() and devctl() messages for /dev/@name@.
//
// Usage: @name@ [-d device] [-b baud] [-p path]
//   -d device  the serial port to read (default /dev/ser3, where qnx-mac vm serial attach puts the
//              first board); a FIFO or a pseudo-terminal works too, which is how the test feeds it
//   -b baud    set the port's rate; by default it is left as it is. A board bridged into the VM gets
//              its rate on the Mac (vm serial attach --baud), so this matters only on real hardware
//   -p path    the path to serve (default /dev/@name@)
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
// Each open() of the device gets an "open control block" (OCB). This server extends the library's
// with the reading that open() is served, so it says so before <sys/iofunc.h>, which then uses
// struct reading_ocb wherever a handler takes an OCB.
struct reading_ocb;
#define IOFUNC_OCB_T struct reading_ocb
#include <sys/iofunc.h>
#include <sys/dispatch.h>

#include "@name@/@name@.h"

// What the two threads share, under the lock.
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static char latest[@NAME_C@_LINE_MAX + 2];  // the latest reading, with "\n", as a string
static struct @name_c@_stats stats;

// An open() of the device: the library's OCB first, then the reading it serves, taken by its first
// read() that finds one, so that a reader with a small buffer gets the rest of the same reading.
struct reading_ocb {
    iofunc_ocb_t base;
    size_t length;  // 0 until a read() has found a reading
    char reading[@NAME_C@_LINE_MAX + 2];
};

static const char *device = @NAME_C@_DEVICE;
static speed_t speed;  // 0: leave the port's rate as it is
static iofunc_attr_t attr;

// Opens the port for reading and, if it is a terminal, puts it in raw mode: bytes arrive as they
// were sent, with no echo, no line editing and no translation of line endings. What the device sent
// before the port was opened is thrown away, so that a reading is never older than the server.
//
// The open doesn't wait: O_NONBLOCK keeps it from waiting for a FIFO's writer, or for a serial line's
// carrier, and is cleared at once, so that read() waits for data as usual.
static int open_port(void) {
    int fd = open(device, O_RDONLY | O_NOCTTY | O_NONBLOCK);
    if (fd == -1) return -1;
    int flags = fcntl(fd, F_GETFL);
    if (flags == -1 || fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) == -1) {
        int e = errno;
        close(fd);
        errno = e;
        return -1;
    }
    struct termios t;
    if (tcgetattr(fd, &t) == 0) {
        cfmakeraw(&t);
        // CLOCAL ignores the modem lines, so a port with no carrier signal (a virtio port, a
        // board's USB serial chip) works; it also means that a hang-up doesn't end a read, which
        // then waits for data that may never come (see the README).
        t.c_cflag |= CLOCAL | CREAD;
        t.c_cc[VMIN] = 1;             // read() returns as soon as one byte is there
        t.c_cc[VTIME] = 0;
        if (speed != 0) cfsetspeed(&t, speed);
        if (tcsetattr(fd, TCSANOW, &t) == -1) {
            perror("@name@: tcsetattr");
        }
        tcflush(fd, TCIFLUSH);
    }
    // Not a terminal (a FIFO, say): nothing to set.
    return fd;
}

// Keeps a complete line as the latest reading. Called with the line's bytes, without its "\n".
static void take_line(const char *line, size_t n) {
    if (n > 0 && line[n - 1] == '\r') n--;  // "\r\n" endings, as many boards send
    if (n == 0) return;                      // blank lines carry no reading
    pthread_mutex_lock(&lock);
    if (n > @NAME_C@_LINE_MAX) {
        stats.dropped++;
    } else {
        memcpy(latest, line, n);
        latest[n] = '\n';
        latest[n + 1] = '\0';
        stats.lines++;
    }
    pthread_mutex_unlock(&lock);
}

// The reader thread: reads the port for as long as the server runs. When a read ends (a FIFO
// whose writer went away, or that has none yet) or fails (a device that went away), it opens the
// port again a second later; the latest reading stays served meanwhile.
static void *reader(void *arg) {
    int fd = *(int *)arg;  // the port, which main opened
    char line[@NAME_C@_LINE_MAX + 1];  // room for a "\r" after the longest reading
    size_t used = 0;
    int overlong = 0;  // inside a line that was already too long: skip to its end
    for (;;) {
        if (fd == -1) {
            fd = open_port();
            if (fd == -1) {
                sleep(1);
                continue;
            }
        }
        char buf[256];
        ssize_t n = read(fd, buf, sizeof buf);
        if (n <= 0) {
            if (n == -1 && errno == EINTR) continue;
            close(fd);
            fd = -1;
            used = 0;
            overlong = 0;
            pthread_mutex_lock(&lock);
            stats.reopens++;
            pthread_mutex_unlock(&lock);
            sleep(1);
            continue;
        }
        pthread_mutex_lock(&lock);
        stats.bytes += (uint64_t)n;
        pthread_mutex_unlock(&lock);
        for (ssize_t i = 0; i < n; i++) {
            if (buf[i] == '\n') {
                if (!overlong) take_line(line, used);
                used = 0;
                overlong = 0;
            } else if (overlong) {
                continue;
            } else if (used < sizeof line) {
                line[used++] = buf[i];
            } else {
                // Longer than any reading can be: drop the line, and skip to its end.
                overlong = 1;
                used = 0;
                pthread_mutex_lock(&lock);
                stats.dropped++;
                pthread_mutex_unlock(&lock);
            }
        }
    }
    return NULL;
}

// read(): the latest reading, from the reader's offset, then end of file. The first read() of an
// open() that finds a reading keeps a copy of it in the OCB: the rest of the reading comes from
// there, however small the reader's buffer, while the reader thread goes on taking new lines. So
// each open() gives one reading, and `cat /dev/@name@` prints it once.
static int io_read(resmgr_context_t *ctp, io_read_t *msg, struct reading_ocb *ocb) {
    int status = iofunc_read_verify(ctp, msg, &ocb->base, NULL);
    if (status != EOK) return status;
    if ((msg->i.xtype & _IO_XTYPE_MASK) != _IO_XTYPE_NONE) return ENOSYS;

    if (ocb->length == 0) {
        pthread_mutex_lock(&lock);
        ocb->length = strlen(latest);
        memcpy(ocb->reading, latest, ocb->length);
        pthread_mutex_unlock(&lock);
    }
    size_t offset = ocb->base.offset < (off_t)ocb->length ? (size_t)ocb->base.offset : ocb->length;
    size_t n = ocb->length - offset;
    if (n > _IO_READ_GET_NBYTES(msg)) n = _IO_READ_GET_NBYTES(msg);
    ocb->base.offset += n;
    if (n > 0) ocb->base.attr->flags |= IOFUNC_ATTR_ATIME;
    // The reply is sent after this handler returns, straight from the OCB, which lives until the
    // client closes: the reader thread never touches it.
    _IO_SET_READ_NBYTES(ctp, n);
    return _RESMGR_PTR(ctp, ocb->reading + offset, n);
}

// write(): the device is read-only (0444), but root may open it for writing anyway, and the
// library's default write handler would then take the bytes and throw them away. Say so instead.
static int io_write(resmgr_context_t *ctp, io_write_t *msg, struct reading_ocb *ocb) {
    (void)ctp;
    (void)msg;
    (void)ocb;
    return EROFS;
}

// The library calls these to make and free each open()'s OCB, through the mount structure below.
static struct reading_ocb *ocb_calloc(resmgr_context_t *ctp, iofunc_attr_t *attr_) {
    (void)ctp;
    (void)attr_;
    return calloc(1, sizeof(struct reading_ocb));
}

static void ocb_free(struct reading_ocb *ocb) {
    free(ocb);
}

// devctl(): DCMD_@NAME_C@_GET_STATS, and the commands every device answers.
static int io_devctl(resmgr_context_t *ctp, io_devctl_t *msg, struct reading_ocb *ocb) {
    int status = iofunc_devctl_default(ctp, msg, &ocb->base);
    if (status != _RESMGR_DEFAULT) return status;
    if (msg->i.dcmd != DCMD_@NAME_C@_GET_STATS) return ENOTTY;
    // The client's buffer (msg->i.nbytes) must hold the counters.
    if (msg->i.nbytes < sizeof(struct @name_c@_stats)) return EINVAL;

    struct @name_c@_stats reply;
    pthread_mutex_lock(&lock);
    reply = stats;
    pthread_mutex_unlock(&lock);
    memset(&msg->o, 0, sizeof msg->o);
    msg->o.nbytes = sizeof reply;
    memcpy(_DEVCTL_DATA(msg->o), &reply, sizeof reply);
    return _RESMGR_PTR(ctp, &msg->o, sizeof msg->o + sizeof reply);
}

int main(int argc, char **argv) {
    const char *path = @NAME_C@_PATH;
    int opt;
    while ((opt = getopt(argc, argv, "d:b:p:")) != -1) {
        switch (opt) {
        case 'd': device = optarg; break;
        case 'p': path = optarg; break;
        case 'b': {
            char *end;
            long rate = strtol(optarg, &end, 10);
            if (*end != '\0' || rate <= 0) {
                fprintf(stderr, "@name@: -b needs a rate in bits per second, such as 115200\n");
                return 2;
            }
            speed = (speed_t)rate;  // QNX's speed_t values are the rates themselves
            break;
        }
        default:
            fprintf(stderr, "usage: %s [-d device] [-b baud] [-p path]\n", argv[0]);
            return 2;
        }
    }

    // Open the port here, before the path appears: a wrong device is an error at once, rather than
    // a server that never has a reading, and nothing the device sends is missed.
    static int fd;
    fd = open_port();
    if (fd == -1) {
        fprintf(stderr, "@name@: %s: %s\n", device, strerror(errno));
        return 1;
    }
    pthread_t thread;
    int e = pthread_create(&thread, NULL, reader, &fd);
    if (e != 0) {
        fprintf(stderr, "@name@: pthread_create: %s\n", strerror(e));
        return 1;
    }

    // The resource manager, as in the resmgr template: default handlers for everything but read(),
    // write() and devctl(). Clients can't write: the device is read-only (0444), and a write by
    // root, who may open it for writing anyway, gives EROFS.
    dispatch_t *dpp = dispatch_create();
    if (dpp == NULL) {
        perror("@name@: dispatch_create");
        return 1;
    }
    static resmgr_connect_funcs_t connect_funcs;
    static resmgr_io_funcs_t io_funcs;
    iofunc_func_init(_RESMGR_CONNECT_NFUNCS, &connect_funcs, _RESMGR_IO_NFUNCS, &io_funcs);
    io_funcs.read = io_read;
    io_funcs.write = io_write;
    io_funcs.devctl = io_devctl;
    iofunc_attr_init(&attr, S_IFCHR | 0444, NULL, NULL);
    // The OCBs are this server's own (struct reading_ocb): the mount structure tells the library
    // how to make and free them.
    static iofunc_funcs_t ocb_funcs = {.nfuncs = _IOFUNC_NFUNCS, .ocb_calloc = ocb_calloc, .ocb_free = ocb_free};
    static iofunc_mount_t mount = {.funcs = &ocb_funcs};
    attr.mount = &mount;

    resmgr_attr_t rattr;
    memset(&rattr, 0, sizeof rattr);
    rattr.nparts_max = 1;
    rattr.msg_max_size = 2048;
    // As in the resmgr template: a new server of a path goes in front of the one that has it, so a
    // path that already exists is refused rather than hidden.
    struct stat existing;
    if (stat(path, &existing) == 0) {
        fprintf(stderr, "@name@: %s already exists, served by another program: choose another path with -p\n", path);
        return 1;
    }
    if (resmgr_attach(dpp, &rattr, path, _FTYPE_ANY, 0, &connect_funcs, &io_funcs, &attr) == -1) {
        perror("@name@: resmgr_attach");  // EPERM: not root
        return 1;
    }
    dispatch_context_t *ctp = dispatch_context_alloc(dpp);
    if (ctp == NULL) {
        perror("@name@: dispatch_context_alloc");
        return 1;
    }
    printf("@name@: reading %s, serving %s\n", device, path);
    fflush(stdout);
    for (;;) {
        if (dispatch_block(ctp) == NULL) {
            perror("@name@: dispatch_block");
            return 1;
        }
        dispatch_handler(ctp);
    }
}
