// @name@: a resource manager that serves one device, /dev/@name@ by default.
//
// A resource manager is an ordinary program that takes over a path. When a client calls open(),
// read(), write() or devctl() on that path, the C library sends a message to this program, which
// answers it. The client can't tell it apart from a driver in a kernel.
//
// This device holds a few bytes:
//   - write() replaces what it holds (up to @NAME_C@_CAPACITY bytes; a write of nothing empties
//     it);
//   - read() returns it, from the reader's own offset, so `cat /dev/@name@` prints it once;
//   - devctl(DCMD_@NAME_C@_GET_STATS) returns counters, devctl(DCMD_@NAME_C@_RESET) empties it.
//
// Usage: @name@ [-p path]
//
// Attaching a path needs root (or the PROCMGR_AID_PATHSPACE ability): qnx-mac run runs programs as
// root. When the program ends, however it ends, QNX takes the path away.
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
// <sys/iofunc.h> comes before <sys/dispatch.h>: it defines the types that the dispatch layer's
// handlers take.
#include <sys/iofunc.h>
#include <sys/dispatch.h>

#include "@name@/@name@.h"

// The device's state. One thread handles every message (see main), so nothing needs a lock.
static char data[@NAME_C@_CAPACITY];
static size_t length;
static struct @name_c@_stats stats;
// The device's attributes: owner, permissions, times and size, which stat() and `ls -l` show.
static iofunc_attr_t attr;

// read(): copies what the device holds from the open file's offset onwards.
static int io_read(resmgr_context_t *ctp, io_read_t *msg, iofunc_ocb_t *ocb) {
    // Checks that the client opened the device for reading. The iofunc_*_verify() helpers do the
    // POSIX checks so that each handler doesn't have to.
    int status = iofunc_read_verify(ctp, msg, ocb, NULL);
    if (status != EOK) return status;
    // Only plain reads: no pread()-style offsets or other extended types.
    if ((msg->i.xtype & _IO_XTYPE_MASK) != _IO_XTYPE_NONE) return ENOSYS;

    // ocb is the "open control block": one per open(), so each client has its own offset.
    size_t offset = ocb->offset < (off_t)length ? (size_t)ocb->offset : length;
    size_t n = length - offset;
    if (n > _IO_READ_GET_NBYTES(msg)) n = _IO_READ_GET_NBYTES(msg);
    ocb->offset += n;
    if (n > 0) {
        stats.reads++;
        ocb->attr->flags |= IOFUNC_ATTR_ATIME;  // stat() shows a new access time
    }
    // Reply with the bytes straight from the buffer: _RESMGR_PTR makes a one-part reply, and the
    // count is what read() returns to the client.
    _IO_SET_READ_NBYTES(ctp, n);
    return _RESMGR_PTR(ctp, data + offset, n);
}

// write(): replaces what the device holds; a write of no bytes empties it.
static int io_write(resmgr_context_t *ctp, io_write_t *msg, iofunc_ocb_t *ocb) {
    int status = iofunc_write_verify(ctp, msg, ocb, NULL);
    if (status != EOK) return status;
    if ((msg->i.xtype & _IO_XTYPE_MASK) != _IO_XTYPE_NONE) return ENOSYS;

    size_t n = _IO_WRITE_GET_NBYTES(msg);
    if (n > sizeof data) return EFBIG;
    // The data follows the message's header. resmgr_msgget() copies it from the client, including
    // any part that didn't fit in the receive buffer (rattr.msg_max_size in main).
    if (resmgr_msgget(ctp, data, n, sizeof msg->i) == -1) return errno;
    length = n;
    stats.writes++;
    attr.nbytes = (off_t)length;  // the size stat() shows
    ocb->attr->flags |= IOFUNC_ATTR_MTIME | IOFUNC_ATTR_CTIME;
    _IO_SET_WRITE_NBYTES(ctp, n);  // what write() returns to the client
    return EOK;
}

// devctl(): the device's own commands, from @name@.h.
static int io_devctl(resmgr_context_t *ctp, io_devctl_t *msg, iofunc_ocb_t *ocb) {
    // The commands that every device answers (DCMD_ALL_*) are handled here. _RESMGR_DEFAULT means
    // "not one of those".
    int status = iofunc_devctl_default(ctp, msg, ocb);
    if (status != _RESMGR_DEFAULT) return status;

    // Each command checks its client itself (the library's iofunc_devctl_verify() is deprecated in
    // 8.0): a command that changes the device needs an open() for writing (ocb->ioflag holds the
    // open's _IO_FLAG_RD and _IO_FLAG_WR), and one that returns data needs room for it
    // (msg->i.nbytes is the size of the client's buffer).
    switch (msg->i.dcmd) {
    case DCMD_@NAME_C@_GET_STATS: {
        if (msg->i.nbytes < sizeof(struct @name_c@_stats)) return EINVAL;
        struct @name_c@_stats reply = stats;
        reply.bytes = (uint32_t)length;
        // The reply's data goes right after its header, in the buffer the message came in.
        memset(&msg->o, 0, sizeof msg->o);
        msg->o.nbytes = sizeof reply;
        memcpy(_DEVCTL_DATA(msg->o), &reply, sizeof reply);
        return _RESMGR_PTR(ctp, &msg->o, sizeof msg->o + sizeof reply);
    }
    case DCMD_@NAME_C@_RESET:
        if ((ocb->ioflag & _IO_FLAG_WR) == 0) return EBADF;
        length = 0;
        attr.nbytes = 0;
        memset(&stats, 0, sizeof stats);
        memset(&msg->o, 0, sizeof msg->o);
        return _RESMGR_PTR(ctp, &msg->o, sizeof msg->o);
    default:
        // What devctl() returns for a command the device doesn't know.
        return ENOTTY;
    }
}

int main(int argc, char **argv) {
    const char *path = @NAME_C@_PATH;
    int opt;
    while ((opt = getopt(argc, argv, "p:")) != -1) {
        if (opt == 'p') {
            path = optarg;
        } else {
            fprintf(stderr, "usage: %s [-p path]\n", argv[0]);
            return 2;
        }
    }

    // The dispatch layer receives messages on a channel and calls the handler for each.
    dispatch_t *dpp = dispatch_create();
    if (dpp == NULL) {
        perror("@name@: dispatch_create");
        return 1;
    }
    // Start from the default handlers, which do the POSIX work (open, close, stat, permissions,
    // locking), and replace the three that this device does itself.
    static resmgr_connect_funcs_t connect_funcs;
    static resmgr_io_funcs_t io_funcs;
    iofunc_func_init(_RESMGR_CONNECT_NFUNCS, &connect_funcs, _RESMGR_IO_NFUNCS, &io_funcs);
    io_funcs.read = io_read;
    io_funcs.write = io_write;
    io_funcs.devctl = io_devctl;
    // A character device that everyone may read and write; owner and group from this process.
    iofunc_attr_init(&attr, S_IFCHR | 0666, NULL, NULL);

    resmgr_attr_t rattr;
    memset(&rattr, 0, sizeof rattr);
    rattr.nparts_max = 1;        // replies have one part (_RESMGR_PTR)
    rattr.msg_max_size = 2048;   // the receive buffer; resmgr_msgget() fetches longer writes
    // _FTYPE_ANY: clients open the path with any kind of open(). The flags (0) attach just this
    // path, not a directory of names below it (_RESMGR_FLAG_DIR). With no ordering flag
    // (_RESMGR_FLAG_BEFORE or _AFTER), QNX resolves servers of the same path last in, first out:
    // this one would go in front of a server that already has the path, even /dev/null's. Hence
    // the check below; a server that attaches the path between the check and this call would
    // still be hidden by this one.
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
    printf("@name@: serving %s\n", path);
    fflush(stdout);

    // One thread receives each message and calls its handler, one message at a time. That is
    // enough for a device whose handlers never wait. One that waits in a handler (for hardware, or
    // another server) would hold up every other client: use a thread pool (thread_pool_create()),
    // and protect the device's state with a mutex.
    for (;;) {
        if (dispatch_block(ctp) == NULL) {
            perror("@name@: dispatch_block");
            return 1;
        }
        dispatch_handler(ctp);
    }
}
