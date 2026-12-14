# tally: the debugging codelab's program

The code of the codelab [Debug a QNX program on your Mac](../debugging.md), a CMake project with the
layout and presets that `qnx-mac new` writes:

- `start/` holds the two files the codelab starts from, `src/tally.c` with its five planted bugs and
  `CMakeLists.txt` with its first two tests.
- This folder holds the project as you end it: `src/tally.c` with every bug fixed, and
  `CMakeLists.txt` with the two tests that step 11 adds.

To build and test the finished program on QNX:

```sh
cmake --preset qnx
cmake --build --preset qnx
qnx-mac vm start
ctest --preset qnx
```

`tests/codelab-debugging.sh` in this repository follows the codelab on QNX: it checks that each bug
shows up as the codelab says, and that it is gone after its fix.
