// Run by try_run on QNX, when tests/cmake.sh --target makes qnx-mac run the emulator: prints its
// arguments and the system's name, and exits with a status of its own.
#include <stdio.h>
#include <sys/utsname.h>

int main(int argc, char** argv) {
    struct utsname system;
    if (uname(&system) != 0) {
        return 1;
    }
    printf("%s %d %s %s\n", system.sysname, argc - 1, argv[1], argv[argc - 1]);
    return 5;
}
