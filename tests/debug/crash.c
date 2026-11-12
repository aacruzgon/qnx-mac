/* A crash for tests/vscode-core.sh: main calls depth with a null pointer, which faults on line 9. The
   test checks main's frame at line 18 and its variables, local (7) and nowhere (0x0). */
#include <stdio.h>

static int depth(int n, int *p)
{
    /* -O0, so that n and the frames stay as written. */
    (void)p;
    return n + *p;
}

int main(int argc, char **argv)
{
    int local = argc * 7;
    int *nowhere = (int *)0;
    (void)argv;
    printf("about to crash %d\n", local);
    return depth(local, nowhere);
}
