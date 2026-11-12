# Designs

Designs for features not built yet. Each one says what was tested (with the command), what comes
from QNX's documentation, and what is still unverified.

## Inspecting and starting QNX programs

Three features for working on a QNX program from the Mac: seeing what its threads did, opening its
crashes, and starting a new one. Spiked on 2026-11-12 against QNX 8.0.0 in the persistent VM; the
spikes' programs are in [spikes/](spikes/).

| Document | Feature | Size |
| --- | --- | --- |
| [trace.md](trace.md) | `qnx-mac trace`: a kernel event trace of a program (QNX's `tracelogger` in the VM, the SDP's `traceprinter` in the container), converted to a JSON file that ui.perfetto.dev and `chrome://tracing` open, with a summary for agents | medium |
| [core.md](core.md) | `qnx-mac core`: a crash in `run` keeps its core file with the binary that crashed, on the Mac; `core show` gives every thread's backtrace, `core debug` opens GDB; VS Code and MCP open them too | medium |
| [new.md](new.md) | `qnx-mac new`: project templates (resource manager, message-passing server and client, pulse timer, C and C++ apps) with CMake, clangd, VS Code and a test that `ctest` runs on QNX | medium |

The order to build them: `core` first (smallest change to existing commands, and every crash
benefits), then `new` (independent), then `trace`.

### Decisions for the owner

1. **Traces**: persistent VM only at first (recommended), or one-shot runs too, over the console?
   ([trace.md](trace.md#decisions-for-the-owner))
2. **Trace defaults**: a 64 MB limit, and kernel calls included? ([trace.md](trace.md#decisions-for-the-owner))
3. **Cores**: kept on every crash by default (recommended), or only with `run --core`? Carried back
   from one-shot runs over the console (about 190 KB/s, capped at 16 MB gzipped)?
   ([core.md](core.md#decisions-for-the-owner))
4. **Core size**: `dumper -H 128M` (no memory in cores of processes over 128 MB, since the VM's
   `/data` is 257 MB), a larger data partition, or no limit? ([core.md](core.md#decisions-for-the-owner))
5. **A core whose binary doesn't match** (by build ID): an error unless `--force` (recommended), or a
   warning? ([core.md](core.md#matching-the-core-with-its-binary-and-debug-information))
6. **Templates**: the five, or also a combined `sensor` template for the positioning project? Code
   that `qnx-mac new` writes usable under any license (recommended), or Apache-2.0?
   ([new.md](new.md#decisions-for-the-owner))

### What the spikes didn't settle

- Whether the trace JSON renders as intended in ui.perfetto.dev: its structure was checked, but no
  browser here could load it. Recording [the spike's trace](trace.md#the-spike) again (six
  commands) and dragging the JSON into the page settles it.
- VS Code opening a core and a generated project (the GDB/MI path was tested, not the editor).
- `tracelogger`'s ring and time-based modes, and `dumper`'s `-H` and `-z`: documented, not run.
