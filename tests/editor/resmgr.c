// A small resource manager, for tests/editor.sh: clangd must check it with <sys/iofunc.h> and
// <sys/dispatch.h> from the SDP. It is also a real program: one thread serves /dev/qnx-mac-hello,
// the main thread reads it back, and the program exits 0 if it read the text.
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
// <sys/iofunc.h> first, as QNX documents: it sets the OCB type that <sys/dispatch.h> uses.
#include <sys/iofunc.h>
#include <sys/dispatch.h>
#include <sys/neutrino.h>
#include <unistd.h>

#define DEVICE "/dev/qnx-mac-hello"

static char text[] = "hello from a QNX resource manager\n";
static resmgr_connect_funcs_t connect_funcs;
static resmgr_io_funcs_t io_funcs;
static iofunc_attr_t attr;

static int io_read(resmgr_context_t* ctp, io_read_t* msg, iofunc_ocb_t* ocb) {
    int status = iofunc_read_verify(ctp, msg, ocb, NULL);
    if (status != EOK) {
        return status;
    }
    if ((msg->i.xtype & _IO_XTYPE_MASK) != _IO_XTYPE_NONE) {
        return ENOSYS;
    }
    size_t length = sizeof text - 1;
    size_t offset = ocb->offset < (off_t)length ? (size_t)ocb->offset : length;
    size_t nbytes = length - offset;
    if (nbytes > msg->i.nbytes) {
        nbytes = msg->i.nbytes;
    }
    ocb->offset += nbytes;
    if (nbytes > 0) {
        ocb->attr->flags |= IOFUNC_ATTR_ATIME;
    }
    _IO_SET_READ_NBYTES(ctp, nbytes);
    SETIOV(ctp->iov, text + offset, nbytes);
    return _RESMGR_NPARTS(1);
}

static void* serve(void* arg) {
    dispatch_context_t* ctp = arg;
    for (;;) {
        if (dispatch_block(ctp) == NULL) {
            perror("resmgr: dispatch_block");
            return NULL;
        }
        dispatch_handler(ctp);
    }
}

int main(void) {
    dispatch_t* dpp = dispatch_create();
    if (dpp == NULL) {
        perror("resmgr: dispatch_create");
        return 1;
    }
    iofunc_func_init(_RESMGR_CONNECT_NFUNCS, &connect_funcs, _RESMGR_IO_NFUNCS, &io_funcs);
    io_funcs.read = io_read;
    iofunc_attr_init(&attr, S_IFNAM | 0444, NULL, NULL);
    attr.nbytes = sizeof text - 1;

    resmgr_attr_t resmgr_attr;
    memset(&resmgr_attr, 0, sizeof resmgr_attr);
    resmgr_attr.nparts_max = 1;
    resmgr_attr.msg_max_size = 2048;
    // _RESMGR_FLAG_SELF: without it, QNX hides the path from the process that serves it.
    if (resmgr_attach(dpp, &resmgr_attr, DEVICE, _FTYPE_ANY, _RESMGR_FLAG_SELF, &connect_funcs, &io_funcs, &attr) == -1) {
        perror("resmgr: resmgr_attach");
        return 1;
    }
    dispatch_context_t* ctp = dispatch_context_alloc(dpp);
    pthread_t server;
    if (ctp == NULL || pthread_create(&server, NULL, serve, ctp) != 0) {
        perror("resmgr: server thread");
        return 1;
    }

    char buffer[64] = {0};
    ssize_t got = -1;
    int fd = open(DEVICE, O_RDONLY);
    if (fd == -1) {
        perror("resmgr: open " DEVICE);
    } else {
        got = read(fd, buffer, sizeof buffer - 1);
        if (got == -1) {
            perror("resmgr: read " DEVICE);
        }
        close(fd);
    }
    int ok = got == (ssize_t)(sizeof text - 1) && strcmp(buffer, text) == 0;
    printf("resmgr: read %zd bytes from %s: %s", got, DEVICE, ok ? buffer : "FAIL\n");
    return ok ? 0 : 1;
}
