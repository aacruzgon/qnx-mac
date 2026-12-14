# The code of "Develop for QNX with an AI coding agent"

The projects of the codelab [Develop for QNX with an AI coding agent](../ai-agents.md):

- [start](start) is `tally`, the program you hand to the agent. It has two bugs for the agent to
  find with QNX's own tools: a crash on a reading without `=` (from the core file) and a leak of
  every sensor's name (with QNX's heap checker). Copy it out and put it under git, as step 2 says.
- [finished](finished) is the project as the codelab's recorded Claude Code sessions left it: the
  crash fixed with a test for it, and the leak fixed. An agent writes different code each time, so
  yours will differ in the details.

Both build for QNX 8.0 with qnx-mac's CMake presets and run their tests on QNX:

```sh
cmake --preset qnx
cmake --build --preset qnx
ctest --preset qnx
```

[tests/codelab-ai-agents.sh](../../../tests/codelab-ai-agents.sh) checks both projects on QNX.
