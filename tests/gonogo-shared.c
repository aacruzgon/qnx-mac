// Checks shared libraries built with `qnx-clang -shared` on QNX 8.0. One source, three parts:
//   -DGONOGO_LIBRARY  the library a program links against, libgonogo-shared-c.so.1
//   -DGONOGO_PLUGIN   a plugin the program loads with dlopen, libgonogo-plugin-c.so
//   neither           the program. tests/target-tests.sh builds all three, and runs the program with
//                     the two libraries next to it, installed with `qnx-mac run --file`.
// Prints "gonogo: ok|FAIL <check>" lines and a final "gonogo: PASS|FAILED <program>".
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int library_add(int a, int b);
int library_constructed(void);
const char* library_text(void);
int library_tls_next(void);
int library_interposed(void);
int library_calls_interposed(void);
extern int library_data;

#if defined(GONOGO_LIBRARY)

int library_data = 40;
static int constructed = 0;
static _Thread_local int tls_value = 100;

__attribute__((constructor)) static void library_init(void) {
    constructed = 1;
    library_data += 2;
}

int library_add(int a, int b) {
    return a + b;
}

int library_constructed(void) {
    return constructed;
}

// Uses libc from inside the library, which needs the DT_NEEDED entry the link wrote.
const char* library_text(void) {
    static char text[32];
    snprintf(text, sizeof text, "library %d", library_data);
    return text;
}

int library_tls_next(void) {
    return ++tls_value;
}

// The program defines library_interposed() too, and its definition wins, also for this call from
// inside the library, as with GCC: the compiler mustn't inline the library's own.
int library_interposed(void) {
    return 1;
}

int library_calls_interposed(void) {
    return library_interposed();
}

#elif defined(GONOGO_PLUGIN)

// The plugin needs the library, so dlopen must load the plugin's dependency if it isn't loaded yet.
int plugin_constructed = 0;

__attribute__((constructor)) static void plugin_init(void) {
    plugin_constructed = library_data;
}

int plugin_add_twice(int a, int b) {
    return library_add(a, b) * 2;
}

#else

static int failures = 0;

static void report(const char* name, int ok) {
    printf("gonogo: %s %s\n", ok ? "ok" : "FAIL", name);
    if (!ok) {
        ++failures;
    }
}

int library_interposed(void) {
    return 2;
}

static int check_plugin(void) {
    void* plugin = dlopen("libgonogo-plugin-c.so", RTLD_NOW);
    if (plugin == NULL) {
        printf("gonogo: dlopen: %s\n", dlerror());
        return 0;
    }
    int* constructed = dlsym(plugin, "plugin_constructed");
    int (*add_twice)(int, int) = (int (*)(int, int))dlsym(plugin, "plugin_add_twice");
    int ok = constructed != NULL && add_twice != NULL && *constructed == 42 && add_twice(3, 4) == 14;
    return dlclose(plugin) == 0 && ok;
}

int main(int argc, char** argv) {
    (void)argc;
    printf("gonogo: start %s\n", argv[0]);

    report("library-function", library_add(2, 3) == 5);
    report("library-constructor", library_constructed() == 1);
    report("library-data", library_data == 42);
    report("library-calls-libc", strcmp(library_text(), "library 42") == 0);
    report("library-tls", library_tls_next() == 101 && library_tls_next() == 102);
    report("dlopen-plugin", check_plugin());
    report("program-interposes-library-function", library_calls_interposed() == 2);

    printf("gonogo: %s %s\n", failures == 0 ? "PASS" : "FAILED", argv[0]);
    return failures == 0 ? 0 : 1;
}

#endif
