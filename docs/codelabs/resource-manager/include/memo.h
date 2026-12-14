// What the memo resource manager and its clients share.
#ifndef MEMO_H
#define MEMO_H

// The path the server takes over.
#define MEMO_PATH "/dev/memo"

// The longest memo, in bytes: a longer write() fails with EFBIG.
#define MEMO_MAX 256

#endif
