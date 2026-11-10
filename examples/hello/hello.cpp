// A small QNX program: reports the system it runs on and the clock resolution the kernel provides.
#include <cstdio>
#include <string>

#include <sys/neutrino.h>
#include <sys/syspage.h>
#include <sys/utsname.h>

int main() {
    utsname system{};
    uname(&system);
    std::string greeting = std::string("Hello from ") + system.sysname + " " + system.release;
    std::printf("%s on %s (%s)\n", greeting.c_str(), system.machine, system.nodename);
    std::printf("CPU clock: %llu cycles per second\n",
                static_cast<unsigned long long>(SYSPAGE_ENTRY(qtime)->cycles_per_sec));
    return 0;
}
