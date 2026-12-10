# Through MCP instead

If your client has qnx-mac's MCP server (tools named `qnx_doctor`, `qnx_build`, `qnx_run`,
`qnx_cargo_build`, `qnx_cargo_test`, `qnx_debug_start` and so on), you can use those instead of the
CLI (`qnx_run` and `qnx_debug_start` take an `env` object, as `--env` does): they take the same programs and
return the same JSON fields. A call that would take longer than 45 seconds returns a job or session
id with `"state": "running"`; call `qnx_job_wait` or `qnx_debug_wait` with it until it is done. Paths
must be inside the server's root directories (`qnx_status` lists them). The person adds the server
with `qnx-mac mcp install --client <client>`; see the README's "The MCP server" section, and
`docs/mcp.md`'s "Client support" in the checkout for each client's steps and limits. Don't
install it yourself unless they ask. The `qnx_serial_` tools (list, attach, detach, reset, record,
info, replay, step) are there only if the person started the server with `--allow-serial`, since
they reach their hardware; `qnx_serial_record` is a job like a run. In the same way `qnx_vm_shell`
(a command as root on QNX) needs `--allow-vm-shell`, and `qnx_debug_console` (any GDB command)
`--allow-gdb-console`; without them, ask the person rather than look for another way. After `qnx_run`
reports a `core`, `qnx_core_show` with its `id` gives every thread's frames in one call, and
`qnx_debug_start` with `mode` core and `core_id` opens it for variables; `qnx_core_list` and
`qnx_core_delete` manage them.
`qnx_run` and `qnx_cargo_test` take `memcheck` (`report`, `leaks` or `abort`), `memcheck_stacks` and
`memcheck_status`, as `--memcheck` does, and return `memcheck` (at most 16 errors and leaks, 8 frames
each, with `server_omitted` saying what was left out; the counts are of all) and `ubsan`;
`qnx_core_show`'s threads have `ubsan_check`. `qnx_run` and `qnx_cargo_test` also take `coverage`
(`qnx_run` `coverage_dir` and `coverage_continuous` too), and `qnx_coverage_report` gives a coverage
directory's summary and the files with the most lines never run ([coverage.md](coverage.md)).
`qnx_trace` is `qnx-mac trace` (a job like a run, persistent VM only), and `qnx_trace_query` reads the
trace file it wrote: the slices of one thread (`pid`, `tid`), a time window or some `kinds` (`state`,
`cpu`, `ipc`, `user`, `interrupt`, `kernel`), at most 500.
`qnx_log` is `qnx-mac log` (read-only, `wait_seconds` instead of a follow); `qnx_run`'s `log` is `--log`.
`qnx_vm_forward_add`, `qnx_vm_forward_list` and `qnx_vm_forward_remove` are `qnx-mac vm forward`,
always on the Mac's `127.0.0.1`; they are listed by default.
The server also serves this skill over MCP's skills extension: `skill://qnx-mac/SKILL.md` and
`skill://qnx-mac/references/<topic>.md`, which you read through the server like any resource (in
Claude Code the skill is listed as `qnx-mac:qnx-mac`). A link in the skill, such as
[coverage.md](coverage.md), is relative to the file that holds it, under `skill://qnx-mac`.
`qnx_project_templates` and `qnx_project_new` are `qnx-mac new --list` and `qnx-mac new` (into a
directory that doesn't exist or is empty, never with `--force`); build and test the project with the
CMake commands in `next`.
