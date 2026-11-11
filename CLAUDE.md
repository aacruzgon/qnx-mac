@AGENTS.md

## Claude Code

- `tests/target-tests.sh` and `qnx-mac run` can take longer than the Bash tool's default
  two-minute timeout. Give `target-tests.sh` a Bash timeout of eight minutes, and
  `qnx-mac run --timeout <s>` a Bash timeout of at least `<s>` plus a minute (the default
  `--timeout` is 300 seconds).
