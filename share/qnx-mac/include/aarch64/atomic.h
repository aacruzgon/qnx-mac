/*
 * qnx-mac's <aarch64/atomic.h>. The qnx-clang drivers put this directory ahead of the SDP's headers,
 * for this one file only.
 *
 * Why it exists: <atomic.h> ends by including the SDP's <aarch64/atomic.h>, whose inline assembly
 * ties a pointer input to a 32-bit output. GCC accepts that and Clang rejects it ("unsupported inline
 * asm: input with type 'volatile unsigned int *' matching output with type 'unsigned int'"), so any
 * source that includes <atomic.h> fails to compile with Clang, whether or not it uses the functions.
 *
 * atomic_add(), atomic_add_value() and the rest of the public API are functions in QNX's libc, and
 * <atomic.h> declares them: the same library calls that qcc's output makes, whichever compiler built
 * the program. What the replaced header adds are its inline forms, one family for the LL/SC
 * instructions and one for the ARMv8.1 LSE instructions. This defines those twenty functions with the
 * same names, argument and return types: the _value forms return the previous value. It is our own
 * code, written with compiler builtins, and it defines only its include guard as a macro after it ends.
 *
 * Memory ordering: the SDP's LL/SC forms use load-acquire and store-release exclusives (ldaxr, stlxr)
 * and its LSE forms use the -al instructions (ldaddal and so on), so each operation is both an acquire
 * and a release and is a compiler barrier. __ATOMIC_SEQ_CST is at least that strong, and on AArch64 it
 * compiles to those same instructions: ldaxr and stlxr at the default -march=armv8-a, and the -al
 * instructions with -march=armv8.1-a. tests/driver-args.sh checks that the object code keeps them.
 * Nothing weaker is used even where it would compile the same, so a later compiler can't weaken it.
 *
 * The compiler chooses the instructions, so both families use LL/SC unless -march includes LSE. That
 * changes nothing for callers: the operations and their ordering are the same, and the lse_ family
 * also runs on CPUs without LSE, where the SDP's would trap.
 */
#ifndef _AARCH64_ATOMIC_H_INCLUDED
#define _AARCH64_ATOMIC_H_INCLUDED

#ifndef _ATOMIC_H_INCLUDED
#error Include <atomic.h>, not <aarch64/atomic.h>.
#endif

#define __QNX_MAC_ATOMIC_OP(__family, __op, __builtin, __operand)                                     \
  static __inline__ unsigned __attribute__((__unused__)) __family##_atomic_##__op##_value(            \
      volatile unsigned *const __loc, unsigned const __arg) {                                         \
    return __atomic_fetch_##__builtin(__loc, __operand, __ATOMIC_SEQ_CST);                            \
  }                                                                                                   \
  static __inline__ void __attribute__((__unused__)) __family##_atomic_##__op(                        \
      volatile unsigned *const __loc, unsigned const __arg) {                                         \
    (void)__family##_atomic_##__op##_value(__loc, __arg);                                             \
  }

#define __QNX_MAC_ATOMIC_FAMILY(__family)                                                             \
  __QNX_MAC_ATOMIC_OP(__family, add, add, __arg)                                                      \
  __QNX_MAC_ATOMIC_OP(__family, sub, sub, __arg)                                                      \
  __QNX_MAC_ATOMIC_OP(__family, set, or, __arg)                                                       \
  __QNX_MAC_ATOMIC_OP(__family, clr, and, ~__arg)                                                     \
  __QNX_MAC_ATOMIC_OP(__family, toggle, xor, __arg)

__QNX_MAC_ATOMIC_FAMILY(llsc)
__QNX_MAC_ATOMIC_FAMILY(lse)

#undef __QNX_MAC_ATOMIC_FAMILY
#undef __QNX_MAC_ATOMIC_OP

#endif
