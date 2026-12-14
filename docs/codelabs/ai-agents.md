# Develop for QNX with an AI coding agent

**Estimated time:** 45 minutes · **Level:** beginner (you know C; no QNX or AI-agent experience needed)

## What you'll build

You'll connect Claude Code, and then Claude Desktop, to QNX 8.0 through qnx-mac's MCP server and
Agent Skill. Then you'll hand a small QNX program to the agent and watch it work:

- it builds the program, runs it on QNX, and finds why it crashes from the core file QNX wrote;
- it fixes the bug, adds a test, and runs the tests on QNX;
- asked only whether the program leaks memory, it picks QNX's heap checker by itself, finds the leak
  and proves the fix;
- in Claude Desktop, it measures which functions the tests never reach, with code coverage taken on
  QNX.

You stay in control the whole time: you'll see what the agent may do without asking, what it can
never do, and how to review its change before you keep it.

## What you'll learn

- How a QNX program crashes: the signal (`SIGSEGV`), the exit status (139), and the core file that
  QNX's `dumper` writes, which a debugger reads to say where the program was.
- What QNX's heap checker, `librcheck`, is: a `malloc` library loaded in front of the C library's,
  which tracks every block and reports the ones nobody frees.
- How a program built for QNX runs: in QNX 8.0 under QEMU on your Mac, as root, in a virtual
  machine that stays up so each run takes about a second.
- How coverage counts made on QNX come back to the Mac and become a report.
- How an agent's reach is bounded: the tools it is given, the directories it may use, and the
  permission prompts you answer.

## What you need

- A Mac with Apple Silicon where qnx-mac is installed and set up, and `qnx-mac doctor` says `ok` to
  everything. If you haven't done that yet, follow the README's [Quick start](../../README.md#quick-start)
  first; it installs QNX's SDP under your own QNX license.
- [Claude Code](https://code.claude.com/docs) 2.1.331 or later, signed in. For step 8,
  [Claude Desktop](https://claude.ai/download) too.
- CMake 3.24 or later (`brew install cmake`) and git.

The sessions below were recorded with Claude Code 2.1.346. An agent doesn't say the same words
twice: yours will choose its own wording, and sometimes another order of tool calls, but it reaches
the same results.

## 1. How an agent reaches QNX

An AI coding agent such as Claude Code works by calling **tools**: read a file, edit it, run a
command. The **Model Context Protocol** (MCP) is an open standard for adding tools to an agent. An
**MCP server** is a program that the agent's app starts on your Mac. It lists its tools, each with a
name, a description and the parameters it takes, and the model decides which ones to call. qnx-mac's
MCP server turns qnx-mac into tools that return JSON, so the agent never has to scrape a terminal.

An **Agent Skill** is a folder of instructions, with a `SKILL.md` at its top, that an agent reads when
a task calls for it. qnx-mac's skill teaches the loop that QNX work needs: build, run on QNX, read the
JSON, fix, run again. It also says what each exit status means, which tool to reach for when a program
crashes, leaks or hangs, and what to leave to you, such as installing the SDP.

What qnx-mac's tools let an agent do, in groups:

| Tools | What the agent can do with them |
| --- | --- |
| `qnx_doctor`, `qnx_status` | Check the setup; see the VM, jobs and the directories it may use |
| `qnx_vm_start`, `qnx_vm_stop`, `qnx_vm_processes` | Start and stop the QNX virtual machine; list its processes |
| `qnx_build` | Compile and link a QNX program with Clang |
| `qnx_run`, `qnx_job_wait`, `qnx_job_cancel` | Run a program on QNX, with the heap checker, coverage or its system log if asked |
| `qnx_core_list`, `qnx_core_show`, `qnx_core_delete` | Read the core file of a crash: every thread's stack |
| `qnx_debug_start` and nine more `qnx_debug_` tools | Debug with GDB: breakpoints, stepping, variables, memory |
| `qnx_trace`, `qnx_trace_query` | Record a QNX kernel event trace and read it |
| `qnx_log` | Read QNX's system log |
| `qnx_coverage_report` | Say which lines and functions the tests never ran |
| `qnx_cargo_build`, `qnx_cargo_test` | Build and test Rust programs |
| `qnx_vm_forward_add`, `_list`, `_remove` | Reach a QNX server from the Mac's `127.0.0.1` |
| `qnx_project_templates`, `qnx_project_new` | Start a new project from a template |

Those are the 33 tools listed by default. Three more groups exist only if you turn them on, and step 7
says why.

Before you connect an agent, make sure qnx-mac itself works:

```sh
qnx-mac doctor
```

```text
qnx-mac 0.1.0 (Homebrew)
ok    host               macOS 27.2.1 on Apple Silicon
ok    clang              Homebrew clang version 23.1.7
ok    lld                Homebrew LLD 23.1.7 (compatible with GNU linkers)
ok    container-runtime  docker context orbstack
ok    tools-image        qnx-mac-tools:8.0, built from this qnx-mac's Dockerfile
ok    sdp                QNX SDP 8.0.0 in volume qnx-mac-sdp
ok    license            activated in volume qnx-mac-sdp
ok    target-files       /Users/you/.qnx-mac/qnx800
ok    qemu               QEMU emulator version 11.1.4
ok    persistent-vm      not running
ok    coverage-runtime   not built (optional: built at the first link with -fprofile-instr-generate, or by qnx-mac coverage runtime, once its sources are fetched from GitHub; offline, set QNX_MAC_COVERAGE_SOURCES to an llvm-project checkout at llvmorg-23.1.7)
```

**If it doesn't work:** fix what `doctor` reports first; each line that isn't `ok` says how. The
agent can't fix your setup for you, and the skill tells it not to try.

## 2. Get the starting project

The program you'll hand to the agent is `tally`. It reads sensor readings such as `temp=21.5` from
its command line and prints each sensor's count, minimum, maximum and mean. It is a small CMake
project, laid out the way `qnx-mac new` lays one out, with a library (`src/tally.c`), the program
(`src/main.c`) and a test (`tests/tally_test.c`) that CMake's `ctest` runs on QNX.

It has two bugs. Don't fix them yourself: that's the agent's job. Copy the project out of qnx-mac's
repository and put it under git, so that you can review every change the agent makes:

```sh
git clone --depth 1 https://github.com/aacruzgon/qnx-mac.git ~/qnx-mac-src
cp -R ~/qnx-mac-src/docs/codelabs/ai-agents/start ~/tally
cd ~/tally
git init -q
git add .
git commit -qm "tally: the starting project"
git log --oneline
```

```text
9b761b7 tally: the starting project
```

Your commit's hash will differ. Have a look at the start of `tally_add` in `src/tally.c`, which turns
one argument into a reading:

```c
int tally_add(struct tally *t, const char *line) {
    const char *eq = strchr(line, '=');
    // An empty name or an empty value isn't a reading.
    if (eq == line || eq[1] == '\0')
        return -1;
```

`strchr` returns a pointer to the first `=` in the line. Keep that in mind for step 5.

## 3. Connect Claude Code

`qnx-mac mcp install` adds qnx-mac's server to an agent's configuration. Run it in the project, so
that the project becomes the server's **root**, the one directory its tools may read programs from
and build into:

```sh
cd ~/tally
qnx-mac mcp install --client claude-code
```

```text
Added qnx-mac to Claude Code's user configuration (Added stdio MCP server qnx-mac to user config).
Start a new Claude Code session; claude mcp list shows the server.
```

It ran `claude mcp add-json` for you, with an entry named `qnx-mac` that starts `qnx-mac mcp serve
--root ~/tally`, and a `PATH` that holds docker, QEMU and ssh. To give the server more projects, run
it again with one `--root <dir>` for each.

Claude Code gets qnx-mac's skill from the server: it lists it as `qnx-mac:qnx-mac`. Codex, and
Claude Code's headless `claude -p` mode, don't load skills from a server, so link the skill into your
skills folders as well:

```sh
qnx-mac skill install
```

```text
Claude Code: linked ~/.claude/skills/qnx-mac -> /opt/homebrew/opt/qnx-mac/share/qnx-mac/skills/qnx-mac; created ~/.claude/skills
Codex and Agent Skills tools: linked ~/.agents/skills/qnx-mac -> /opt/homebrew/opt/qnx-mac/share/qnx-mac/skills/qnx-mac; created ~/.agents/skills
Agents see the skill in their next session.
```

With both, Claude Code lists the skill twice, as `qnx-mac` and `qnx-mac:qnx-mac`, which does no
harm; `qnx-mac skill status` explains it. Other agents take the server with one command each:
`qnx-mac mcp install --client codex` (Codex), `--client vscode` (GitHub Copilot in VS Code), and
`--client zed`, which prints the entry to paste into Zed's settings.

Start Claude Code once in the project and accept its question about trusting the folder. Then check
the server from your terminal:

```sh
claude mcp list
```

```text
Checking MCP server health…

qnx-mac: /opt/homebrew/opt/qnx-mac/bin/qnx-mac mcp serve --root /Users/you/tally - ✔ Connected
```

Inside Claude Code, `/mcp` shows the same server and its tools.

**If it doesn't work:** ``Not checked (folder not trusted; run `claude` here)`` means you haven't
started `claude` in `~/tally` and trusted it yet. `Failed to connect` means the server didn't start:
run `qnx-mac doctor` again.

## 4. Your first prompt: check the setup and start QNX

Start Claude Code in the project:

```sh
cd ~/tally
claude
```

Type this prompt:

> Check that qnx-mac is set up, then start the QNX virtual machine.

The first time it calls each qnx-mac tool, Claude Code asks for your permission; allow it. Here is
what the agent did in our session: the tool calls (`→`) and what the server answered (`←`), trimmed
to the fields that matter.

```text
→ qnx_status {}
← {"vm": {"state": "stopped", ...}, "server": {"roots": ["/Users/you/tally"], "vm_shell": "disabled", ...}}
→ qnx_doctor {}
← {"ok": true, "version": "0.1.0", "checks": [{"name": "host", "status": "ok", ...}, ...]}
→ qnx_vm_start {}
← {
    "job": "job_04852d2e",
    "kind": "vm_start",
    "state": "finished",
    "elapsed_seconds": 15.1,
    "result": {
      "ok": true,
      "state": "running",
      "healthy": true,
      "pid": 44481,
      "image_built": true,
      ...
    }
  }
```

And it answered:

> qnx-mac is set up and the QNX VM is running and healthy (PID 44481). It booted in about 15
> seconds, which included building its disk image on this first start. [...] It keeps running after
> this session ends, so stop it with `qnx_vm_stop` when you're done.

What happened on QNX's side: qnx-mac booted QNX 8.0 in QEMU, which emulates an Arm (aarch64) board.
This **persistent VM** keeps running, so each later run only copies the program in over SSH and
starts it, in about a second. The first start also builds the VM's disk image (`"image_built":
true`), so later starts take only a few seconds. A tool call never lasts more than 45 seconds:
anything longer becomes a **job**, and the agent waits for it with `qnx_job_wait`.

## 5. Fix a crash from its core file

Now the real work. Type:

> tally crashes on QNX when I run it as build/tally temp=21.5 temp=19 humidity pressure=101.3. Build
> it with CMake (cmake --preset qnx, then cmake --build --preset qnx), run that on QNX, and find out
> from the core file why it crashes. Then fix the bug, add a test for it, and run the tests with ctest
> --preset qnx.

Claude Code asks before it runs `cmake` and `ctest` in your shell, and before it edits a file. Read
each request, then allow it. Our agent first loaded the qnx-mac skill, read the sources, built the
project, and then:

```text
→ qnx_run {"program": "/Users/you/tally/build/tally", "args": ["temp=21.5", "temp=19", "humidity", "pressure=101.3"], "timeout_seconds": 300}
← {
    "state": "finished",
    "result": {
      "ok": false,
      "exit_code": 139,
      "signal": "SIGSEGV",
      "signal_source": "core",
      "core": {
        "id": "tally-20261214-004734-638993",
        "path": "/Users/you/.qnx-mac/cores/tally-20261214-004734-638993/core",
        "bytes": 1900544,
        "pid": 638993,
        "build_id": "5ef64b04ba0d1cf7fa7791e612fb2b2b",
        "skipped": null
      },
      "vm": "persistent",
      ...
    }
  }
→ qnx_core_show {"id": "tally-20261214-004734-638993", "max_frames": 10}
← {
    "ok": true,
    "signal": "SIGSEGV",
    "args": ["temp=21.5", "temp=19", "humidity", "pressure=101.3"],
    "qnx_command": "/tmp/qnx-mac-ce8fe589319dabd2/tally",
    "build_id_match": true,
    "faulting_thread": 1,
    "threads": [
      {
        "id": 1,
        "frames": [
          {"level": 0, "function": "tally_add", "file": "/Users/you/tally/src/tally.c", "line": 25, ...},
          {"level": 1, "function": "main", "file": "/Users/you/tally/src/main.c", "line": 16, ...}
        ],
        ...
      }
    ],
    ...
  }
```

Here is what that means on QNX. The program read memory at an address no page is mapped at, so the
processor faulted and the kernel sent it the signal `SIGSEGV` (segmentation violation). Nothing in
`tally` catches that signal, so it ended the process. qnx-mac reports that as a shell does: signal
11, so exit status 128 + 11 = **139**. Before the process went away, QNX's **`dumper`**, a
service that watches for processes killed by such signals, wrote a **core file**: the process's
memory and registers at the moment of the crash. qnx-mac copied it to the Mac with the binary that
crashed (`"signal_source": "core"` says the core confirms the signal), and `qnx_core_show` read it
with GDB to get every thread's stack. `build_id_match` says the program on the Mac is the very build
that crashed, so the line numbers are right.

Frame 0 is line 25 of `src/tally.c`: `if (eq == line || eq[1] == '\0')`. The argument `humidity` has
no `=`, so `strchr` returned `NULL`, and `eq[1]` read address 1. The agent's fix and test:

```text
→ Edit src/tally.c
-    // An empty name or an empty value isn't a reading.
-    if (eq == line || eq[1] == '\0')
+    // A line without '=', an empty name or an empty value isn't a reading.
+    if (eq == NULL || eq == line || eq[1] == '\0')
→ Edit tests/tally_test.c
+    check(tally_add(&t, "humidity") == -1 && tally_add(&t, "") == -1, "a line without '=' is refused");
→ Edit CMakeLists.txt  (a new test, tally_skips_bad_reading, that runs your exact command line on QNX)
→ Bash cmake --preset qnx >/dev/null && cmake --build --preset qnx 2>&1 | grep -iE "warn|error|Built target" ; ctest --preset qnx 2>&1 | tail -15
← ...
  100% tests passed out of 3
```

It ended with:

> **Why it crashed:** I built with your presets and ran `build/tally temp=21.5 temp=19 humidity
> pressure=101.3` on QNX. It died with SIGSEGV (exit 139). The core file shows the crash at
> `src/tally.c:25` in `tally_add`, called from `main.c:16`. [...]
>
> I also noticed a separate memory leak, which I didn't change: `tally_free` frees the sensor array
> but not each sensor's name, which `strndup` allocated. It doesn't cause this crash, but I can fix it
> if you'd like.

Your agent may or may not spot the leak now; step 6 finds it either way. Check the result yourself,
in a terminal in `~/tally`. `qnx-mac run` without `--json` prints the program's output and its own
progress lines:

```sh
cd ~/tally
qnx-mac run build/tally temp=21.5 temp=19 humidity pressure=101.3
ctest --preset qnx
```

```text
tally: skipped humidity: not name=value
sensor           n       min       max      mean
pressure         1    101.30    101.30    101.30
temp             2     19.00     21.50     20.25
qnx-mac: exit status 0 after 0.4s
Test project /Users/you/tally/build
    Start 1: tally_test
1/3 Test #1: tally_test .......................   Passed    0.99 sec
    Start 2: tally_table
2/3 Test #2: tally_table ......................   Passed    0.94 sec
    Start 3: tally_skips_bad_reading
3/3 Test #3: tally_skips_bad_reading ..........   Passed    1.41 sec

100% tests passed out of 3

Total Test time (real) =   3.34 sec
```

Each test is a `qnx-mac run` on QNX: the project's `CMakeLists.txt` says so, and the toolchain file
tells CMake where qnx-mac is. The third test is the agent's, so yours may have another name, or
there may be none: in another of our runs the agent put its check only in `tests/tally_test.c`, and
`ctest` ran two tests. Keep the fix:

```sh
git commit -qam "Fix the crash on a reading without '='"
git log --oneline
```

```text
c20ee8b Fix the crash on a reading without '='
9b761b7 tally: the starting project
```

**If it doesn't work:** if `qnx_run` says `"vm": "one-shot"`, the persistent VM wasn't running, so
qnx-mac booted QNX just for that run (about 10 seconds); it still works. If the run returns no
`core` and `core.skipped` says why, read that reason: a core is kept only for a crash.

## 6. Let the agent choose the tool: a memory leak

`tally` is meant to run for days. A program like that must give back every byte it takes, or it slowly
runs out of memory. You won't name any tool this time. Type:

> tally will run for days on a QNX target, so it must not leak memory. Check on QNX that it frees
> everything it allocates, fix what you find, and run the tests again.

Our agent read the skill's reference on memory errors, then built both programs again for QNX's heap
checker and ran them with it:

```text
→ qnx_build {"args": ["-std=gnu11", "-g", "-O0", "-fno-builtin", "-Wall", "-Wextra", "-Iinclude", "tests/tally_test.c", "src/tally.c", "-lm", "-o", "build-memcheck/tally_test"]}
← {"state": "finished", "result": {"ok": true, "exit_code": 0, ...}}
→ qnx_build {"args": ["-std=gnu11", "-g", "-O0", "-fno-builtin", "-Wall", "-Wextra", "-Iinclude", "src/main.c", "src/tally.c", "-lm", "-o", "build-memcheck/tally"]}
← {"state": "finished", "result": {"ok": true, "exit_code": 0, ...}}
→ qnx_run {"program": "build-memcheck/tally_test", "memcheck": "report", "memcheck_stacks": true}
← {
    "result": {
      "ok": true,
      "exit_code": 0,
      ...
      "memcheck": {
        "tool": "librcheck",
        "mode": "report",
        "stacks": true,
        "errors": [],
        "leaks": [
          {
            "address": "0x2da074b670",
            "bytes": 5,
            "allocated_by": "malloc",
            "pid": 1241105,
            "stack": [
              {"function": "strndup", "library": "/proc/boot/libc.so.6", ...},
              {"function": "tally_add", "file": "src/tally.c", "line": 44, ...},
              {"function": "main", "file": "tests/tally_test.c", "line": 19, ...},
              ...
            ]
          },
          {
            "address": "0x2da074bac0",
            "bytes": 9,
            ...
          }
        ],
        "error_count": 0,
        "leak_count": 2,
        "leaked_bytes": 14,
        ...
      }
    }
  }
```

The test passed, but `memcheck` found two leaks. That's QNX's heap checker at work. **`librcheck`** is
a library that QNX ships to replace the C library's `malloc` and `free`. qnx-mac loads it in front of
libc (with `LD_PRELOAD`, which makes QNX's dynamic linker search it first), so every allocation goes
through it. It records each block with the stack that allocated it, checks the arguments of the
string and memory functions against the blocks' bounds, and when the program exits it reports every
block that is still allocated but that no pointer in the program's memory leads to any more: a leak.
The agent built with `-fno-builtin` so that the compiler wouldn't replace calls such as `memcpy` with
inline code that `librcheck` can't see, and with `-g` for line numbers in the stacks.

The two blocks are 5 and 9 bytes: `"temp"` and `"pressure"` with their final `'\0'`, copied by
`strndup` at line 44. `tally_free` frees the array of sensors but never the names inside it. The
agent's fix:

```text
→ Edit src/tally.c
 void tally_free(struct tally *t) {
+    for (size_t i = 0; i < t->len; i++)
+        free(t->sensors[i].name);
     free(t->sensors);
```

It then rebuilt, ran both programs under the heap checker again (`"leak_count": 0`, `"error_count":
0`), and ran `ctest --preset qnx` (3 tests passed). You never said "librcheck" or "memcheck": the
agent chose the tool from the task, as the skill's map of references tells it to. When we ran the
codelab again, the agent made the same fix and went one better: it added two tests to
`CMakeLists.txt` that run under the heap checker with `--memcheck=leaks --memcheck-status 1`, so that
`ctest` fails if a leak ever comes back.

## 7. Safety and control

An agent with tools can do real things, so it's worth knowing exactly what yours could and couldn't do
in the last three steps.

**What the server never does.** No tool runs `qnx-mac setup` or touches your myQNX login or license.
Every path a tool takes must be inside a root (`--root`, here `~/tally`); your home directory's
dot-directories (`~/.ssh`, `~/.config`) and `~/Library` are refused even inside one. `qnx_build`
passes only an allowlist of compiler options to Clang, since some options load plugins or read any
file. Here is the server's answer to a build of a file outside the root, whoever asks:

```text
→ qnx_build {"args": ["/etc/hosts", "-o", "hosts"]}
← The input file /private/etc/hosts is outside the server's root directories: use a path inside one of them (/Users/you/tally), or ask the user to add a root with --root.
```

**What you turn on.** Three groups of tools aren't even listed unless you start the server with
them, because each reaches further: `--allow-vm-shell` adds `qnx_vm_shell`, which runs any command
as root on QNX; `--allow-gdb-console` adds `qnx_debug_console`, which runs any GDB command; and
`--allow-serial` adds eight `qnx_serial_` tools that open the serial devices plugged into your Mac.
Pass them to `qnx-mac mcp install` only when a task needs them. `qnx_status` shows what's on
(`"vm_shell": "disabled"` in step 4).

**What Claude Code asks you first.** Claude Code asks before it uses a tool you haven't allowed,
qnx-mac's included, before it edits a file, and before most shell commands. In our sessions `cat` and
`git ls-files` ran without asking, while `command -v qnx-mac` and `rm` needed approval. Our sessions
ran headless, where nothing can ask, so we allowed only qnx-mac's tools, reading and editing files,
and `cmake` and `ctest` in the shell:

```sh
claude -p "<the prompt>" --allowedTools 'mcp__qnx-mac__*' Read Edit Write Glob Grep 'Bash(cmake:*)' 'Bash(ctest:*)'
```

Everything else was refused, and the agent carried on without it. In step 6 it tried to remove its
scratch build directory, and Claude Code stopped it:

```text
→ Bash rm -rf build-memcheck && git status --short && git diff
← rm in '/Users/you/tally/build-memcheck' needs approval. The path is inside the working directories for this session ('/Users/you/tally'), and Claude Code asks before a shell command creates, changes or removes files there.
```

The agent said so in its summary: "I couldn't delete my scratch build folder `build-memcheck/`
because the command needed approval; it isn't needed and can be removed."

**What stays in QNX.** Programs run as root, but inside the QNX virtual machine, whose network can't
reach your Mac or the internet. Files go into it only through a tool's paths, which the rules above
check. A crash's core file holds the program's memory, so it stays in `~/.qnx-mac/cores` on your Mac.

**Review the change.** The agent's work is just changes in your git tree, so review them as you would
a colleague's:

```sh
git status --short
git diff
```

```text
 M src/tally.c
?? build-memcheck/
diff --git a/src/tally.c b/src/tally.c
index 53c4ee3..cf6100f 100644
--- a/src/tally.c
+++ b/src/tally.c
@@ -78,6 +78,8 @@ void tally_print(const struct tally *t, FILE *out) {
 }
 
 void tally_free(struct tally *t) {
+    for (size_t i = 0; i < t->len; i++)
+        free(t->sensors[i].name);
     free(t->sensors);
     tally_init(t);
 }
```

`??` marks a file git doesn't track: here the agent's scratch build, which it couldn't delete.
Remove it (yours may have used another folder, or one under `build/`, which `.gitignore` already
hides). Then check the agent's claim yourself, with the same heap checker, from the command line, on
the project's own build:

```sh
rm -rf build-memcheck
cmake --build --preset qnx
qnx-mac run --memcheck=leaks build/tally_test
```

```text
[ 33%] Built target tally_lib
[ 66%] Built target tally
[100%] Built target tally_test
ok - a reading is added
...
tally_test: 0 failures
qnx-mac: exit status 0 after 0.3s
qnx-mac: memcheck found no leaks (--memcheck=leaks looks for nothing else)
```

Keep the change:

```sh
git commit -qam "Free each sensor's name in tally_free"
git log --oneline
```

```text
0aa34be Free each sensor's name in tally_free
c20ee8b Fix the crash on a reading without '='
9b761b7 tally: the starting project
```

If you don't like a change, `git checkout -- <file>` throws it away before you commit.

## 8. Ask Claude Desktop about your project

Claude Desktop can use the same server. It has no project folder of its own, so you name the root.
Quit Claude Desktop first, since it rewrites its configuration file while it runs. Then:

```sh
qnx-mac mcp install --client claude-desktop --root ~/tally
```

```text
Wrote mcpServers.qnx-mac in /Users/you/Library/Application Support/Claude/claude_desktop_config.json.
Quit Claude (Claude > Quit Claude) and open it again from the Dock; Settings > Developer shows qnx-mac.
```

The file now holds this entry, next to any other servers and settings that were there before. If the
file already existed, install kept a copy of it as `claude_desktop_config.json.qnx-mac-backup`.

```json
{
  "mcpServers": {
    "qnx-mac": {
      "command": "/opt/homebrew/opt/qnx-mac/bin/qnx-mac",
      "args": [
        "mcp",
        "serve",
        "--root",
        "/Users/you/tally"
      ],
      "env": {
        "PATH": "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
      }
    }
  }
}
```

Apps opened from the Dock get only macOS's minimal `PATH`, which is why the entry carries its own.
Code coverage needs a runtime library built once for QNX from LLVM's sources; build it now, so that
the first coverage run doesn't wait for it:

```sh
qnx-mac coverage runtime
```

```text
qnx-mac: fetching compiler-rt's profile runtime at llvmorg-23.1.7 from https://github.com/llvm/llvm-project, once per LLVM version (a sparse, shallow clone of about 30 MB), for coverage
qnx-mac: building compiler-rt's profile runtime for QNX from llvmorg-23.1.7, for coverage
qnx-mac: built /Users/you/.qnx-mac/coverage/runtime/23.1.7/libclang_rt.profile.a (152362 bytes) from llvmorg-23.1.7 in 2s
/Users/you/.qnx-mac/coverage/runtime/23.1.7/libclang_rt.profile.a
```

Open Claude Desktop from the Dock and ask, in a new chat:

> My QNX project tally is in ~/tally: the library is src/tally.c (its header is in include/), and
> tests/tally_test.c tests it. Which functions in src/tally.c do the tests never reach?

Claude Desktop can't read your files or run commands; it has only qnx-mac's tools, and it asks before
each tool's first use. The session below is the same server entry, started the way Claude Desktop
starts it (from `/`, with that minimal `PATH`), and Claude with only qnx-mac's tools, as in the app:

```text
→ qnx_status {}
← {"vm": {"state": "running", "healthy": true, ...}, "server": {"roots": ["/Users/you/tally"], "vm_shell": "disabled", ...}}
→ qnx_build {"args": ["src/tally.c", "tests/tally_test.c", "-Iinclude", "-g", "-O0", "-fprofile-instr-generate", "-fcoverage-mapping", "-o", "build-cov/tally_test"], "cwd": "/Users/you/tally"}
← {"result": {"ok": false, "exit_code": 1, "diagnostics": "ld.lld: error: undefined symbol: __isfinitef\n>>> referenced by tally.c:30 (src/tally.c:30)\n...", ...}}
→ qnx_build {"args": ["src/tally.c", "tests/tally_test.c", "-Iinclude", "-g", "-O0", "-fprofile-instr-generate", "-fcoverage-mapping", "-o", "build-cov/tally_test", "-lm"], "cwd": "/Users/you/tally"}
← {"result": {"ok": true, "exit_code": 0, "output": "/Users/you/tally/build-cov/tally_test", ...}}
→ qnx_run {"program": "/Users/you/tally/build-cov/tally_test", "coverage": true}
← {"result": {"ok": true, "exit_code": 0, "vm": "persistent", ..., "coverage": {"dir": "/Users/you/tally/build-cov/qnx-coverage", "complete": true, ...}}}
→ qnx_coverage_report {"dir": "/Users/you/tally/build-cov/qnx-coverage", "ignore": ["/tests/"]}
← {
    "ok": true,
    "files": [
      {
        "path": "/Users/you/tally/src/tally.c",
        "summary": {"lines": {"count": 68, "covered": 54, "percent": 79.41}, "functions": {"count": 7, "covered": 5, "percent": 71.43}, ...},
        "uncovered": [[40, 40], [46, 46], [66, 78]],
        "functions_not_run": [
          {"name": "by_name", "line": 66, "count": 0},
          {"name": "tally_print", "line": 71, "count": 0}
        ],
        ...
      }
    ],
    ...
  }
```

> The tests never call two of the seven functions in `src/tally.c`:
>
> - **`by_name`** at `src/tally.c:66`
> - **`tally_print`** at `src/tally.c:71`
>
> [...] **How I measured it:** I built `src/tally.c` and `tests/tally_test.c` with coverage turned
> on, into `build-cov/tally_test`, and ran it on QNX in the VM. [...] The build failed at first with
> undefined `__isfinite*` symbols at `src/tally.c:30`, so I added `-lm`.

Two QNX details showed up on the way. On QNX the maths functions, `isfinite` among them, live in
`libm`, not in libc, so a program that uses them links with `-lm` (the project's `CMakeLists.txt`
does). And coverage works in two halves: Clang builds counters into the program, the program writes
them to a **profile** file on QNX when it exits, and qnx-mac copies the profile back to the Mac, where
LLVM's `llvm-cov` matches it with the binary to say which lines ran.

The answer is right: `tally_print` and its sort helper `by_name` are only used by `main`, which the
test doesn't run. Delete the coverage build when you've read it:

```sh
cd ~/tally
rm -rf build-cov
git status --short
```

The last command prints nothing: the tree is clean.

**If it doesn't work:** if Settings > Developer doesn't show `qnx-mac` as running, read
`~/Library/Logs/Claude/mcp-server-qnx-mac.log`; its first lines are the server's own start-up report.
To give Claude Desktop qnx-mac's skill too, `qnx-mac skill install --zip ~/Downloads` writes a zip to
upload in the app; the README's [Coding agents](../../README.md#coding-agents) section says where.

## 9. Clean up, and what you built

Stop the QNX virtual machine when you're done. It keeps running after Claude quits, so that the next
session starts fast:

```sh
qnx-mac vm stop
```

```text
qnx-mac: the persistent VM has been stopped
```

You connected an AI coding agent to QNX 8.0 and watched it work like a QNX developer:

- It found a crash's cause from the **core file** QNX's `dumper` wrote for a `SIGSEGV`, fixed it, and
  added a test that runs on QNX.
- Asked only for "no leaks", it chose QNX's heap checker, **librcheck**, found two leaked blocks with
  the stack that allocated them, and proved its fix.
- From Claude Desktop, it measured **code coverage** on QNX and named the functions the tests never
  reach.
- It did all that inside limits you set: one root directory, no root shell on QNX unless you allow
  one, and a permission prompt for edits and most commands, with git to review the result.

The finished project, as our sessions left it, is in [ai-agents/finished](ai-agents/finished);
the one you started from is in [ai-agents/start](ai-agents/start).

## Next steps

- Ask your agent for more: a kernel event trace of a program that misses its deadline (`qnx_trace`),
  QNX's system log for a driver that fails silently (`qnx_log`), or a debugging session with
  breakpoints (`qnx_debug_start`). The README's [Coding agents](../../README.md#coding-agents) and
  [The MCP server](../../README.md#the-mcp-server) sections list every tool.
- Read how the server is built and what each client supports in [docs/mcp.md](../mcp.md),
  especially [Client support](../mcp.md#client-support) and
  [What the server refuses](../mcp.md#what-the-server-refuses-in-short).
- Do by hand what the agent did: [Crashes and core files](../../README.md#crashes-and-core-files),
  [Finding memory errors](../../README.md#finding-memory-errors) and
  [Code coverage](../../README.md#code-coverage) in the README.
- QNX's own documentation for the pieces you met: the
  [QNX OS 8.0 documentation](https://www.qnx.com/developers/docs/8.0/), where the *Programmer's
  Guide* explains processes and signals, and the *Utilities Reference* describes `dumper`.
- The [other codelabs](README.md) teach QNX itself: [message passing](message-passing.md),
  [resource managers](resource-manager.md), [debugging](debugging.md) and [Rust on QNX](rust.md).
