// A program from tests/cmake.sh's CMake project, run on QNX. Prints a line and exits 0 if the static
// and shared libraries linked correctly.
#include <cstdio>
extern "C" {
#include "static_math.h"
}
#include "shared_text.h"
int main() {
    std::string text = shared_greeting(triple(14));
    std::printf("cmake-test: %s\n", text.c_str());
    return text == "cmake 42" ? 0 : 1;
}
