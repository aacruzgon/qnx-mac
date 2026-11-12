// demo: a resource manager that serves one device, /dev/demo by default.
//
// - write() replaces what the device holds (up to 4 KiB);
// - read() returns it, from the reader's own offset, so `cat /dev/demo` prints it once;
// - devctl(DCMD_DEMO_GET_STATS) returns counters, devctl(DCMD_DEMO_RESET) empties the device.
//
// Usage: demo [-p path]
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
// <sys/iofunc.h> comes before <sys/dispatch.h>: it sets the types that <sys/dispatch.h> uses.
#include <sys/iofunc.h>
#include <sys/dispatch.h>

#include "demo.h"

#define CAPACITY 4096

static char data[CAPACITY];
static size_t length;
static struct demo_stats stats;
static iofunc_attr_t attr;

static int io_read(resmgr_context_t *ctp, io_read_t *msg, iofunc_ocb_t *ocb) {
    int status = iofunc_read_verify(ctp, msg, ocb, NULL);
    if (status != EOK) return status;
    // Only plain reads: no pread-style offsets or other extended types.
    if ((msg->i.xtype & _IO_XTYPE_MASK) != _IO_XTYPE_NONE) return ENOSYS;

    size_t offset = ocb->offset < (off_t)length ? (size_t)ocb->offset : length;
    size_t n = length - offset;
    if (n > _IO_READ_GET_NBYTES(msg)) n = _IO_READ_GET_NBYTES(msg);
    ocb->offset += n;
    if (n > 0) {
        stats.reads++;
        ocb->attr->flags |= IOFUNC_ATTR_ATIME;
    }
    // Reply with the bytes straight from our buffer: one part, no copy.
    _IO_SET_READ_NBYTES(ctp, n);
    return _RESMGR_PTR(ctp, data + offset, n);
}

static int io_write(resmgr_context_t *ctp, io_write_t *msg, iofunc_ocb_t *ocb) {
    int status = iofunc_write_verify(ctp, msg, ocb, NULL);
    if (status != EOK) return status;
    if ((msg->i.xtype & _IO_XTYPE_MASK) != _IO_XTYPE_NONE) return ENOSYS;

    size_t n = _IO_WRITE_GET_NBYTES(msg);
    if (n > CAPACITY) return EFBIG;
    // The data follows the message header; resmgr_msgget() copies it from the client, also the
    // part that didn't fit in the receive buffer.
    if (resmgr_msgget(ctp, data, n, sizeof msg->i) == -1) return errno;
    length = n;
    stats.writes++;
    attr.nbytes = (off_t)length;
    ocb->attr->flags |= IOFUNC_ATTR_MTIME | IOFUNC_ATTR_CTIME;
    _IO_SET_WRITE_NBYTES(ctp, n);
    return EOK;
}

static int io_devctl(resmgr_context_t *ctp, io_devctl_t *msg, iofunc_ocb_t *ocb) {
    // The commands every device has (DCMD_ALL_*) are handled for us.
    int status = iofunc_devctl_default(ctp, msg, ocb);
    if (status != _RESMGR_DEFAULT) return status;

    switch (msg->i.dcmd) {
    case DCMD_DEMO_GET_STATS: {
        struct demo_stats reply = stats;
        reply.bytes = (uint32_t)length;
        // The reply's data goes right after its header, in the same buffer as the message.
        memset(&msg->o, 0, sizeof msg->o);
        msg->o.nbytes = sizeof reply;
        memcpy(_DEVCTL_DATA(msg->o), &reply, sizeof reply);
        return _RESMGR_PTR(ctp, &msg->o, sizeof msg->o + sizeof reply);
    }
    case DCMD_DEMO_RESET:
        length = 0;
        attr.nbytes = 0;
        memset(&stats, 0, sizeof stats);
        memset(&msg->o, 0, sizeof msg->o);
        return _RESMGR_PTR(ctp, &msg->o, sizeof msg->o);
    default:
        return ENOTTY;  // what devctl() gives for a command a device doesn't know
    }
}

int main(int argc, char **argv) {
    const char *path = DEMO_PATH;
    int opt;
    while ((opt = getopt(argc, argv, "p:")) != -1) {
        if (opt == 'p') {
            path = optarg;
        } else {
            fprintf(stderr, "usage: %s [-p path]\n", argv[0]);
            return 2;
        }
    }

    dispatch_t *dpp = dispatch_create();
    if (dpp == NULL) {
        perror("demo: dispatch_create");
        return 1;
    }
    // Start from the default handlers, which do the POSIX work (open, close, stat, permissions),
    // and replace the three this device does itself.
    static resmgr_connect_funcs_t connect_funcs;
    static resmgr_io_funcs_t io_funcs;
    iofunc_func_init(_RESMGR_CONNECT_NFUNCS, &connect_funcs, _RESMGR_IO_NFUNCS, &io_funcs);
    io_funcs.read = io_read;
    io_funcs.write = io_write;
    io_funcs.devctl = io_devctl;
    iofunc_attr_init(&attr, S_IFCHR | 0666, NULL, NULL);

    resmgr_attr_t rattr;
    memset(&rattr, 0, sizeof rattr);
    rattr.nparts_max = 1;
    rattr.msg_max_size = 2048;
    if (resmgr_attach(dpp, &rattr, path, _FTYPE_ANY, 0, &connect_funcs, &io_funcs, &attr) == -1) {
        perror("demo: resmgr_attach");  // EPERM: QNX gives the right to attach a path to root
        return 1;
    }
    dispatch_context_t *ctp = dispatch_context_alloc(dpp);
    if (ctp == NULL) {
        perror("demo: dispatch_context_alloc");
        return 1;
    }
    printf("demo: serving %s\n", path);
    fflush(stdout);
    // One thread receives each message and calls the handler for it. A device that may block in a
    // handler uses a thread pool instead (thread_pool_create).
    for (;;) {
        if (dispatch_block(ctp) == NULL) {
            perror("demo: dispatch_block");
            return 1;
        }
        dispatch_handler(ctp);
    }
}
