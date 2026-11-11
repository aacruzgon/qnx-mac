/* A program that needs a shared library installed next to it with --file. */
#include <stdio.h>
int libtwice(int value);
int main(void) {
    int result = libtwice(21);
    printf("result=%d\n", result);
    return result == 42 ? 0 : 1;
}
