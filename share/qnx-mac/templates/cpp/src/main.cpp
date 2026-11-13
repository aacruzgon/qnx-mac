// @name@: prints statistics of the numbers given, or, with none, which system it runs on.
//
// Usage: @name@ [number...]
#include <cstdio>
#include <iostream>
#include <sys/utsname.h>

#include "@name@/@name@.hpp"

int main(int argc, char **argv) {
    if (argc < 2) {
        utsname u{};
        if (uname(&u) == -1) {
            std::perror("@name@: uname");
            return 1;
        }
        std::cout << "Hello from " << u.sysname << ' ' << u.release << " on " << u.machine << '\n';
        return 0;
    }
    @name_c@::Stats stats;
    for (int i = 1; i < argc; ++i) {
        auto x = @name_c@::parse(argv[i]);
        if (!x) {
            std::cerr << "@name@: not a number: " << argv[i] << '\n';
            return 2;
        }
        stats.add(*x);
    }
    std::cout << stats.summary() << '\n';
    return 0;
}
