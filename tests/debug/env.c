/* For --env in tests/debug-tests.sh and env in the MCP server's end-to-end test: prints each variable
   named on the command line, as "env NAME [value]", or "(unset)". A program of its own, so that
   threads.cpp, whose timing the other debug tests depend on, stays as it is. */
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        const char *value = getenv(argv[i]);
        printf("env %s [%s]\n", argv[i], value ? value : "(unset)");
    }
    return 0;
}
