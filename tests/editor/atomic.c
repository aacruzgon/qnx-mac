// tests/editor.sh checks with clangd that code using <atomic.h> has no errors: the driver's flags
// must reach the editor, including the directory with qnx-mac's <aarch64/atomic.h>.
#include <atomic.h>

unsigned counters(volatile unsigned* word) {
    atomic_add(word, 1);
    unsigned previous = atomic_toggle_value(word, 2);
    llsc_atomic_set(word, 4);
    return previous + lse_atomic_clr_value(word, 4);
}
