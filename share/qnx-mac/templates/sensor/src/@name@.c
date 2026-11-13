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
#include <sys/iofunc.h>
#include <sys/dispatch.h>

#include "@name@/@name@.h"

// What the two threads share, under the lock.
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static char latest[@NAME_C@_LINE_MAX + 2];  // the latest reading, with "\n", as a string
static struct @name_c@_stats stats;

static const char *device = @NAME_C@_DEVICE;
static speed_t speed;  // 0: leave the port's rate as it is
static iofunc_attr_t attr;

// Opens the port for reading and, if it is a terminal, puts it in raw mode: bytes arrive as they
// were sent, with no echo, no line editing and no translation of line endings. What the device sent
// before the port was opened is thrown away, so that a reading is never older than the server.
static int open_port(void) {
    int fd = open(device, O_RDONLY | O_NOCTTY);
    if (fd == -1) return -1;
    struct termios t;
    if (tcgetattr(fd, &t) == 0) {
        cfmakeraw(&t);
        t.c_cflag |= CLOCAL | CREAD;  // ignore the modem lines, and receive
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

// The reader thread: reads the port for as long as the server runs. When the port ends (a FIFO's
// writer goes away) or fails (a USB device unplugged on real hardware), it opens it again a second
// later; the latest reading stays served meanwhile.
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

// read(): the latest reading, whole, at the start of the file; then end of file. So each open()
// gives one reading, and `cat /dev/@name@` prints it once. A reader whose buffer is shorter than
// the reading gets its first part.
static int io_read(resmgr_context_t *ctp, io_read_t *msg, iofunc_ocb_t *ocb) {
    int status = iofunc_read_verify(ctp, msg, ocb, NULL);
    if (status != EOK) return status;
    if ((msg->i.xtype & _IO_XTYPE_MASK) != _IO_XTYPE_NONE) return ENOSYS;

    // The reply is sent after this handler returns, when the reader thread may already have
    // changed `latest`: so it is copied first. Only this thread uses `reply`.
    static char reply[sizeof latest];
    size_t n = 0;
    if (ocb->offset == 0) {
        pthread_mutex_lock(&lock);
        n = strlen(latest);
        memcpy(reply, latest, n);
        pthread_mutex_unlock(&lock);
        if (n > _IO_READ_GET_NBYTES(msg)) n = _IO_READ_GET_NBYTES(msg);
        ocb->offset = (off_t)n;  // with no reading yet, still 0: the next read() tries again
        ocb->attr->flags |= IOFUNC_ATTR_ATIME;
    }
    _IO_SET_READ_NBYTES(ctp, n);
    return _RESMGR_PTR(ctp, reply, n);
}

// devctl(): DCMD_@NAME_C@_GET_STATS, and the commands every device answers.
static int io_devctl(resmgr_context_t *ctp, io_devctl_t *msg, iofunc_ocb_t *ocb) {
    int status = iofunc_devctl_default(ctp, msg, ocb);
    if (status != _RESMGR_DEFAULT) return status;
    if (msg->i.dcmd != DCMD_@NAME_C@_GET_STATS) return ENOTTY;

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

    // The resource manager, as in the resmgr template: default handlers for everything but read()
    // and devctl(). Clients can't write: the device is read-only (0444).
    dispatch_t *dpp = dispatch_create();
    if (dpp == NULL) {
        perror("@name@: dispatch_create");
        return 1;
    }
    static resmgr_connect_funcs_t connect_funcs;
    static resmgr_io_funcs_t io_funcs;
    iofunc_func_init(_RESMGR_CONNECT_NFUNCS, &connect_funcs, _RESMGR_IO_NFUNCS, &io_funcs);
    io_funcs.read = io_read;
    io_funcs.devctl = io_devctl;
    iofunc_attr_init(&attr, S_IFCHR | 0444, NULL, NULL);

    resmgr_attr_t rattr;
    memset(&rattr, 0, sizeof rattr);
    rattr.nparts_max = 1;
    rattr.msg_max_size = 2048;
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
