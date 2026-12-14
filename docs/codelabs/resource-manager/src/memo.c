// memo: a resource manager that serves one device, /dev/memo by default. A program that writes to
// the device leaves a memo there; a program that reads the device gets the last memo written.
//
// Usage: memo [path]
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
// <sys/iofunc.h> comes before <sys/dispatch.h>: it defines types that the dispatch layer uses.
#include <sys/iofunc.h>
#include <sys/dispatch.h>

#include "memo.h"

// The memo. One thread handles every message, so nothing here needs a lock.
static char memo[MEMO_MAX] = "no memo yet\n";
static size_t memo_len;
// The device's attributes: its type, permissions, owner, size and times, which ls -l shows.
static iofunc_attr_t attr;

// Handles read(): copies the memo, from where this reader got to, into the reply.
static int memo_read(resmgr_context_t *ctp, io_read_t *msg, iofunc_ocb_t *ocb) {
    // Checks that the client opened the device for reading.
    int status = iofunc_read_verify(ctp, msg, ocb, NULL);
    if (status != EOK) return status;
    // Only plain reads: not pread() and the like, which carry an offset of their own.
    if ((msg->i.xtype & _IO_XTYPE_MASK) != _IO_XTYPE_NONE) return ENOSYS;

    // ocb is this open()'s "open control block". Its offset is where this reader got to.
    size_t offset = ocb->offset < (off_t)memo_len ? (size_t)ocb->offset : memo_len;
    size_t n = memo_len - offset;
    if (n > _IO_READ_GET_NBYTES(msg)) n = _IO_READ_GET_NBYTES(msg);  // no more than asked for
    ocb->offset += n;
    // read() returns n to the client, with n bytes of the memo; 0 bytes means the end of the file.
    _IO_SET_READ_NBYTES(ctp, n);
    return _RESMGR_PTR(ctp, memo + offset, n);
}

// Handles write(): the bytes written become the memo.
static int memo_write(resmgr_context_t *ctp, io_write_t *msg, iofunc_ocb_t *ocb) {
    // Checks that the client opened the device for writing.
    int status = iofunc_write_verify(ctp, msg, ocb, NULL);
    if (status != EOK) return status;
    if ((msg->i.xtype & _IO_XTYPE_MASK) != _IO_XTYPE_NONE) return ENOSYS;

    size_t n = _IO_WRITE_GET_NBYTES(msg);
    if (n > MEMO_MAX) return EFBIG;
    // The bytes follow the message's header. resmgr_msgget() copies them from the client.
    char data[MEMO_MAX];
    if (resmgr_msgget(ctp, data, n, sizeof msg->i) == -1) return errno;
    memcpy(memo, data, n);
    memo_len = n;
    attr.nbytes = (off_t)memo_len;  // the size that stat() shows
    // write() returns n to the client.
    _IO_SET_WRITE_NBYTES(ctp, n);
    return EOK;
}

int main(int argc, char **argv) {
    const char *path = argc > 1 ? argv[1] : MEMO_PATH;
    memo_len = strlen(memo);
    // Standard output may be a pipe: print each line as soon as it is written.
    setvbuf(stdout, NULL, _IOLBF, 0);

    // A second server of a path would hide the first, so refuse a path that already exists.
    struct stat st;
    if (stat(path, &st) == 0) {
        fprintf(stderr, "memo: %s already exists\n", path);
        return 1;
    }

    // The dispatch layer receives messages on a channel and calls a handler for each.
    dispatch_t *dpp = dispatch_create();
    if (dpp == NULL) {
        perror("memo: dispatch_create");
        return 1;
    }
    // Start from the default handlers, which do the POSIX work: open, close, stat, permissions.
    static resmgr_connect_funcs_t connect_funcs;
    static resmgr_io_funcs_t io_funcs;
    iofunc_func_init(_RESMGR_CONNECT_NFUNCS, &connect_funcs, _RESMGR_IO_NFUNCS, &io_funcs);
    // Then replace the ones for the messages this device answers itself.
    io_funcs.read = memo_read;
    io_funcs.write = memo_write;
    // A character device that everyone may read and write.
    iofunc_attr_init(&attr, S_IFCHR | 0666, NULL, NULL);
    attr.nbytes = (off_t)memo_len;

    // Takes over the path: from now on, the messages for it come to this program.
    if (resmgr_attach(dpp, NULL, path, _FTYPE_ANY, 0, &connect_funcs, &io_funcs, &attr) == -1) {
        perror("memo: resmgr_attach");
        return 1;
    }
    dispatch_context_t *ctp = dispatch_context_alloc(dpp);
    if (ctp == NULL) {
        perror("memo: dispatch_context_alloc");
        return 1;
    }
    printf("memo: serving %s\n", path);

    for (;;) {
        // Waits for a message, as MsgReceive() does...
        if (dispatch_block(ctp) == NULL) {
            perror("memo: dispatch_block");
            return 1;
        }
        // ...and calls its handler, which replies.
        dispatch_handler(ctp);
    }
}
