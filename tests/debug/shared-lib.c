/* The shared library of the program tests/debug-tests.sh installs with --file. */
int libtwice(int value) {
    int doubled = value * 2;
    return doubled;
}
