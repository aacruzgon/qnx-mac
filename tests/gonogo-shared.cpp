// C++ counterpart of gonogo-shared.c: checks what a mismatched C++ runtime breaks across shared
// libraries on QNX 8.0: static constructors, exceptions, RTTI and standard library types between the
// program and a library, and a plugin loaded with dlopen. One source, three parts:
//   -DGONOGO_LIBRARY  the library a program links against, libgonogo-shared-cpp.so.1
//   -DGONOGO_PLUGIN   a plugin the program loads with dlopen, libgonogo-plugin-cpp.so
//   neither           the program. tests/target-tests.sh builds all three, and runs the program with
//                     the two libraries next to it, installed with `qnx-mac run --file`.
// Prints "gonogo: ok|FAIL <check>" lines and a final "gonogo: PASS|FAILED <program>".
#include <dlfcn.h>
#include <cstdio>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

struct Animal {
    virtual ~Animal() = default;
    virtual std::string name() const = 0;
};

// Defined in the library, thrown from it and caught in the program: the type must match across the
// boundary, which needs one RTTI identity for both.
struct LibraryError : std::runtime_error {
    explicit LibraryError(const std::string& what) : std::runtime_error(what) {}
};

struct Dog : Animal {
    std::string name() const override;
};

std::string library_join(const std::vector<std::string>& parts, char separator);
[[noreturn]] void library_throw(const std::string& what);
std::unique_ptr<Animal> library_make_dog();
int library_statics();

#if defined(GONOGO_LIBRARY)

namespace {
int static_value = 0;
struct Static {
    Static() { static_value = 42; }
};
Static registered;
}  // namespace

std::string Dog::name() const {
    return "dog";
}

std::string library_join(const std::vector<std::string>& parts, char separator) {
    std::string result;
    for (const std::string& part : parts) {
        if (!result.empty()) {
            result += separator;
        }
        result += part;
    }
    return result;
}

void library_throw(const std::string& what) {
    throw LibraryError(what);
}

std::unique_ptr<Animal> library_make_dog() {
    return std::make_unique<Dog>();
}

int library_statics() {
    return static_value;
}

#elif defined(GONOGO_PLUGIN)

struct Cat : Animal {
    std::string name() const override { return "cat"; }
};

extern "C" Animal* plugin_make_cat() {
    return new Cat();
}

// A throw from a plugin that crosses into the program, and a call back into the library.
extern "C" int plugin_rethrow(const char* what) {
    try {
        library_throw(what);
    } catch (const LibraryError&) {
        throw;
    }
}

#else

static int failures = 0;

static void report(const char* name, bool ok) {
    std::printf("gonogo: %s %s\n", ok ? "ok" : "FAIL", name);
    if (!ok) {
        ++failures;
    }
}

static bool check_exception() {
    try {
        library_throw("thrown in the library");
    } catch (const LibraryError& error) {
        return std::string(error.what()) == "thrown in the library";
    } catch (...) {
        return false;
    }
    return false;
}

static bool check_rtti() {
    std::unique_ptr<Animal> animal = library_make_dog();
    return animal->name() == "dog" && dynamic_cast<Dog*>(animal.get()) != nullptr;
}

static bool check_plugin() {
    void* plugin = dlopen("libgonogo-plugin-cpp.so", RTLD_NOW);
    if (plugin == nullptr) {
        std::printf("gonogo: dlopen: %s\n", dlerror());
        return false;
    }
    auto* make_cat = reinterpret_cast<Animal* (*)()>(dlsym(plugin, "plugin_make_cat"));
    auto* rethrow = reinterpret_cast<int (*)(const char*)>(dlsym(plugin, "plugin_rethrow"));
    bool ok = false;
    if (make_cat != nullptr && rethrow != nullptr) {
        std::unique_ptr<Animal> cat(make_cat());
        ok = cat->name() == "cat" && dynamic_cast<Dog*>(cat.get()) == nullptr;
        try {
            rethrow("from the plugin");
            ok = false;
        } catch (const LibraryError& error) {
            ok = ok && std::string(error.what()) == "from the plugin";
        }
    }
    // Destroying the object must run the plugin's vtable, so the plugin is unloaded after it.
    return dlclose(plugin) == 0 && ok;
}

int main(int, char** argv) {
    std::printf("gonogo: start %s\n", argv[0]);

    report("library-static-constructor", library_statics() == 42);
    report("library-standard-types", library_join({"a", "b", "c"}, '-') == "a-b-c");
    report("exception-across-library", check_exception());
    report("rtti-across-library", check_rtti());
    report("dlopen-plugin", check_plugin());

    std::printf("gonogo: %s %s\n", failures == 0 ? "PASS" : "FAILED", argv[0]);
    return failures == 0 ? 0 : 1;
}

#endif
