// Go/no-go test for building QNX 8.0 programs without QNX's compiler driver.
// Exercises what a mismatched toolchain tends to break: static constructors, the C++ runtime,
// exceptions, threads, thread-local storage, floating point, and QNX's own kernel calls.
#include <cmath>
#include <condition_variable>
#include <csetjmp>
#include <csignal>
#include <cstdio>
#include <cstring>
#include <map>
#include <mutex>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

#include <pthread.h>
#include <sched.h>
#include <sys/neutrino.h>
#include <sys/syspage.h>
#include <sys/utsname.h>

namespace {

int failures = 0;

void report(const char* name, bool ok) {
    std::printf("gonogo: %s %s\n", ok ? "ok" : "FAIL", name);
    if (!ok) {
        ++failures;
    }
}

struct StaticInit {
    int value;
    StaticInit() : value(42) {}
};
StaticInit static_init;

thread_local int tls_value = 7;

[[gnu::noinline]] void throw_error(int value) {
    throw std::runtime_error("boom " + std::to_string(value));
}

bool check_exceptions() {
    try {
        throw_error(3);
    } catch (const std::exception& error) {
        return std::strcmp(error.what(), "boom 3") == 0;
    }
    return false;
}

bool check_containers() {
    std::map<std::string, std::vector<int>> values;
    for (int i = 0; i < 1000; ++i) {
        values["key" + std::to_string(i % 10)].push_back(i);
    }
    return values.size() == 10 && values["key3"].size() == 100 && values["key3"][1] == 13;
}

bool check_threads_and_tls() {
    std::mutex mutex;
    std::condition_variable ready;
    int finished = 0;
    int total = 0;

    tls_value = 100;
    std::vector<std::thread> threads;
    for (int i = 1; i <= 4; ++i) {
        threads.emplace_back([&, i] {
            bool fresh = tls_value == 7;  // Each thread must see the initial value, not 100.
            tls_value += i;
            std::lock_guard<std::mutex> lock(mutex);
            total += fresh ? tls_value : -1000;
            ++finished;
            ready.notify_one();
        });
    }
    {
        std::unique_lock<std::mutex> lock(mutex);
        ready.wait(lock, [&] { return finished == 4; });
    }
    for (auto& thread : threads) {
        thread.join();
    }
    return total == 38 && tls_value == 100;  // (7+1)+(7+2)+(7+3)+(7+4)
}

bool check_floating_point() {
    char text[64];
    volatile long double third = 1.0L / 3.0L;
    std::snprintf(text, sizeof text, "%.6Lf %.3f", third, 2.5);
    return std::strcmp(text, "0.333333 2.500") == 0;
}

bool close_to(double value, double expected) {
    return std::fabs(value - expected) < 1e-9;
}

bool check_math() {
    volatile double two = 2.0;
    volatile double zero = 0.0;
    volatile float two_float = 2.0f;
    double infinity = two / zero;
    double not_a_number = zero / zero;
    return close_to(std::sqrt(two), 1.414213562373095) && close_to(std::sin(two), 0.909297426825682)
           && close_to(std::pow(two, 10.0), 1024.0) && close_to(std::log(two), 0.693147180559945)
           && close_to(std::floor(two + 0.5), 2.0) && close_to(std::fmod(7.5, two), 1.5)
           && close_to(std::sqrt(two_float), std::sqrt(static_cast<float>(two_float)))
           && std::isinf(infinity) && !std::isinf(two) && std::isnan(not_a_number) && !std::isnan(two);
}

// QNX's native IPC: a client sends a message through the microkernel and blocks for the reply.
bool check_message_passing() {
    int channel = ChannelCreate(0);
    if (channel == -1) {
        return false;
    }
    bool server_ok = false;
    std::thread server([&] {
        char request[16] = {};
        int receive_id = MsgReceive(channel, request, sizeof request, nullptr);
        server_ok = receive_id > 0 && std::strcmp(request, "ping") == 0;
        const char reply[] = "pong";
        MsgReply(receive_id, 0, reply, sizeof reply);
    });

    bool client_ok = false;
    int connection = ConnectAttach(0, 0, channel, _NTO_SIDE_CHANNEL, 0);
    if (connection != -1) {
        const char request[] = "ping";
        char reply[16] = {};
        client_ok = MsgSend(connection, request, sizeof request, reply, sizeof reply) == 0
                    && std::strcmp(reply, "pong") == 0;
        ConnectDetach(connection);
    }
    server.join();
    ChannelDestroy(channel);
    return server_ok && client_ok;
}

bool check_scheduling() {
    sched_param param{};
    param.sched_priority = 20;
    if (pthread_setschedparam(pthread_self(), SCHED_FIFO, &param) != 0) {
        return false;
    }
    int policy = 0;
    sched_param current{};
    bool ok = pthread_getschedparam(pthread_self(), &policy, &current) == 0 && policy == SCHED_FIFO
              && current.sched_priority == 20;
    param.sched_priority = 10;
    pthread_setschedparam(pthread_self(), SCHED_OTHER, &param);
    return ok;
}

bool check_clock_cycles() {
    uint64_t start = ClockCycles();
    volatile int spin = 0;
    for (int i = 0; i < 100000; ++i) {
        spin = spin + i;
    }
    return ClockCycles() > start && SYSPAGE_ENTRY(qtime)->cycles_per_sec > 0;
}

// <csetjmp>: QNX's setjmp() saves the signal mask and its std::longjmp() is siglongjmp(), which
// restores it. A signal blocked after setjmp() is unblocked again after the jump.
std::jmp_buf jump_buffer;
volatile int jumps = 0;

[[gnu::noinline]] void jump_back() {
    std::longjmp(jump_buffer, 5);
}

bool check_setjmp() {
    sigset_t block, current;
    sigemptyset(&block);
    sigaddset(&block, SIGUSR1);
    sigprocmask(SIG_UNBLOCK, &block, nullptr);
    int value = setjmp(jump_buffer);
    if (value == 0) {
        sigprocmask(SIG_BLOCK, &block, nullptr);
        jumps = jumps + 1;
        jump_back();
    }
    sigprocmask(SIG_SETMASK, nullptr, &current);
    return value == 5 && jumps == 1 && !sigismember(&current, SIGUSR1);
}

}  // namespace

int main(int, char** argv) {
    utsname system{};
    uname(&system);
    std::printf("gonogo: start %s on %s %s %s\n", argv[0], system.sysname, system.release, system.machine);

    report("static-constructors", static_init.value == 42);
    report("exceptions", check_exceptions());
    report("containers", check_containers());
    report("threads-and-tls", check_threads_and_tls());
    report("floating-point", check_floating_point());
    report("math", check_math());
    report("message-passing", check_message_passing());
    report("fifo-scheduling", check_scheduling());
    report("clock-cycles", check_clock_cycles());
    report("setjmp-longjmp", check_setjmp());

    std::printf("gonogo: %s %s\n", failures == 0 ? "PASS" : "FAILED", argv[0]);
    return failures == 0 ? 0 : 1;
}
