// Compile-time checks for tests/editor.sh that clangd sees C++ the way qnx-clang++ compiles it:
// QNX's target and macros, and the SDP's libc++ rather than the Mac's.
#include <cstddef>
#include <string>
#include <type_traits>
#include <vector>
#include <sys/neutrino.h>

#ifdef __QNXNTO__
constexpr bool have_qnxnto = true;
#else
constexpr bool have_qnxnto = false;
#endif
#ifdef __aarch64__
constexpr bool have_aarch64 = true;
#else
constexpr bool have_aarch64 = false;
#endif
#ifdef __LITTLEENDIAN__
constexpr bool have_littleendian = true;
#else
constexpr bool have_littleendian = false;
#endif
#ifdef _LIBCPP_VERSION
constexpr bool have_libcpp = true;
#else
constexpr bool have_libcpp = false;
#endif
#if defined(__APPLE__) || defined(__MACH__)
constexpr bool have_apple = true;
#else
constexpr bool have_apple = false;
#endif

static_assert(__QNX__ == 800, "__QNX__ is 800, as qcc for QNX 8.0 defines it");
static_assert(have_qnxnto, "__QNXNTO__ is defined");
static_assert(have_aarch64, "__aarch64__ is defined");
static_assert(have_littleendian, "__LITTLEENDIAN__ is defined");
static_assert(!have_apple, "not the Mac's own target");
static_assert(have_libcpp, "the C++ library is libc++ (_LIBCPP_VERSION)");
static_assert(__GNUC__ == 12, "__GNUC__ is 12, as for qcc's GCC 12.2");
static_assert(sizeof(long) == 8 && sizeof(void*) == 8, "LP64");
static_assert(sizeof(long double) == 16, "long double is 128-bit");
static_assert(sizeof(wchar_t) == 4, "wchar_t is 32-bit");
static_assert(std::is_unsigned<char>::value, "char is unsigned on aarch64");
static_assert(sizeof(std::string) == 24, "libc++'s std::string on LP64");
static_assert(sizeof(_pulse) == 24, "struct _pulse is complete, from <sys/neutrino.h>");
