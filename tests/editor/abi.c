// Compile-time checks for tests/editor.sh that clangd sees the target qnx-clang compiles for. Each
// check is a _Static_assert, so a wrong target is an error in the editor, not just a warning.
#include <stddef.h>
#include <sys/neutrino.h>

#ifdef __QNXNTO__
#define HAVE_QNXNTO 1
#else
#define HAVE_QNXNTO 0
#endif
#ifdef __aarch64__
#define HAVE_AARCH64 1
#else
#define HAVE_AARCH64 0
#endif
#ifdef __LITTLEENDIAN__
#define HAVE_LITTLEENDIAN 1
#else
#define HAVE_LITTLEENDIAN 0
#endif
#if defined(__APPLE__) || defined(__MACH__)
#define HAVE_APPLE 1
#else
#define HAVE_APPLE 0
#endif

_Static_assert(__QNX__ == 800, "__QNX__ is 800, as qcc for QNX 8.0 defines it");
_Static_assert(HAVE_QNXNTO, "__QNXNTO__ is defined");
_Static_assert(HAVE_AARCH64, "__aarch64__ is defined");
_Static_assert(HAVE_LITTLEENDIAN, "__LITTLEENDIAN__ is defined");
_Static_assert(!HAVE_APPLE, "not the Mac's own target");
_Static_assert(__GNUC__ == 12, "__GNUC__ is 12, as for qcc's GCC 12.2");
_Static_assert(sizeof(long) == 8 && sizeof(void*) == 8, "LP64");
_Static_assert(sizeof(long double) == 16, "long double is 128-bit");
_Static_assert(sizeof(wchar_t) == 4, "wchar_t is 32-bit");
_Static_assert((char)-1 > 0, "char is unsigned on aarch64");
_Static_assert(_NTO_SIDE_CHANNEL != 0, "QNX's own constants come from the SDP's headers");
_Static_assert(sizeof(struct _pulse) == 24, "struct _pulse is complete, from <sys/neutrino.h>");
