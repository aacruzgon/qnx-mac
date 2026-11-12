/*
 * qnx-mac's <setjmp.h>: the SDP's <setjmp.h>, with one declaration ahead of it in C++. The qnx-clang
 * drivers put this directory ahead of the SDP's headers.
 *
 * Why it exists: QNX's libc++ <csetjmp> defines longjmp() as an inline function marked [[noreturn]],
 * after the SDP's <setjmp.h> has declared the same function with __attribute__((__noreturn__)). GCC
 * treats the two spellings as one attribute. Clang requires [[noreturn]] on a function's first
 * declaration and doesn't count the GNU attribute, so `#include <csetjmp>` fails with "'noreturn'
 * attribute does not appear on the first declaration".
 *
 * The fix is one declaration: longjmp() with [[noreturn]], C linkage and the type the SDP gives it (a
 * jmp_buf parameter is a pointer to its struct), made before the SDP's header. The SDP's declaration
 * and libc++'s definition are then later declarations of it, and both compile unchanged. Nothing
 * else changes: setjmp(), longjmp() and the rest are the SDP's and libc++'s, with the SDP's macros
 * that map them to sigsetjmp() and siglongjmp(). C sees only the SDP's header. This defines no macro.
 */
#pragma once

#ifdef __cplusplus
struct _jmp_buf;
/* The parentheses keep the SDP's longjmp() macro from expanding, if it was defined earlier. */
extern "C" [[noreturn]] void(longjmp)(struct _jmp_buf *, int);
#endif

#include_next <setjmp.h>
