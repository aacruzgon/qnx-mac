# GDB's Python, for `qnx-mac debug` at GDB's own prompt (not with --interpreter): tells the person how
# to go on when GDB leaves the program stopped because a thread ended as it resumed the program.
#
# When a thread of the program starts or ends, pdebug stops the program and tells GDB, naming a thread,
# and GDB resumes the program from that thread. Now and then the thread named is one that has just
# ended: GDB can't read its registers, prints "PC register is not available" and gives the prompt back
# with the program stopped on QNX and no stop reported. (This is in GDB's qnx target or pdebug, which
# qnx-mac can't change.) The way on is to select a thread that is alive, then resume.
#
# This only watches: it never resumes the program or types anything, since the person may be typing.
# GDB owns the terminal, and its output, readline, Ctrl-C and paging don't pass through this. At the
# first prompt after the program was resumed and neither stopped nor exited, it looks at each thread
# and, if one can't be read, writes one "qnx-mac:" line naming a thread that is alive to go on from.
# Nothing is done at any other prompt.
#
# It also explains a SIGTRAP stop at a breakpoint GDB had already removed: when two threads reach
# breakpoints at the same moment, GDB reports one stop and QNX keeps the other thread's trap, which it
# reports when the program is resumed, after the breakpoint may have been deleted or a step's own one
# dropped. A breakpoint trap (si_code 1) at an instruction that isn't a trap instruction (BRK) is one of
# those; the line before the next prompt says so and that "continue" goes on. A SIGTRAP of the
# program's own (raise, kill, a BRK in its code) gets no line.
import gdb


class _Watch:
    resumed = False
    stop_thread = None
    late_trap = None


# A breakpoint trap's si_code on QNX (TRAP_BRKPT), and AArch64's BRK instruction, under its mask.
_TRAP_BRKPT = 1
_BRK, _BRK_MASK = 0xD4200000, 0xFFE0001F


def _late_trap(event):
    """Whether a stop is a breakpoint trap at an instruction that isn't a BRK: one GDB had removed."""
    # GDB's Python gives a SIGTRAP stop as a plain StopEvent, as it does the end of a step (whose own
    # breakpoint traps with the same si_code), so GDB's own account of the stop tells them apart.
    if isinstance(event, getattr(gdb, "BreakpointEvent", ())):
        return False
    try:
        if "It stopped with signal SIGTRAP" not in gdb.execute("info program", to_string=True):
            return False
        if int(gdb.parse_and_eval("$_siginfo.si_code")) != _TRAP_BRKPT:
            return False
        pc = gdb.selected_frame().pc()
        word = int.from_bytes(bytes(gdb.selected_inferior().read_memory(pc, 4)), "little")
    except (gdb.error, gdb.MemoryError, ValueError):
        return False
    return word & _BRK_MASK != _BRK


def _on_cont(event):
    _Watch.resumed = True
    _Watch.late_trap = None


def _on_stop(event):
    _Watch.resumed = False
    thread = gdb.selected_thread()
    _Watch.stop_thread = thread.num if thread is not None else None
    _Watch.late_trap = _Watch.stop_thread if _late_trap(event) else None


def _on_exited(event):
    _Watch.resumed = False
    _Watch.stop_thread = None
    _Watch.late_trap = None


def _readable(thread):
    """Whether GDB can read the thread's PC: false for a thread that has ended."""
    try:
        thread.switch()
        frame = gdb.newest_frame()
        frame.pc()
        int(frame.read_register("pc"))
        return True
    except gdb.error:
        return False


def _threads():
    """The numbers of the threads that can be read and of those that can't, or None if there is no
    program to look at."""
    inferior = gdb.selected_inferior()
    if inferior is None or not inferior.pid:
        return None
    threads = sorted((t for t in inferior.threads() if t.is_valid() and not t.is_exited()), key=lambda t: t.num)
    # A thread GDB takes for running means the program wasn't left stopped: nothing to say, and its
    # registers can't be read.
    if not threads or any(t.is_running() for t in threads):
        return None
    selected = gdb.selected_thread()
    live, dead = [], []
    try:
        for thread in threads:
            (live if _readable(thread) else dead).append(thread.num)
    finally:
        # Leave GDB on the thread it was on, the dead one included, as it would be without this.
        if selected is not None and selected.is_valid():
            selected.switch()
    return live, dead


def hint(live, dead, stop_thread):
    """The line to write, given the threads, or None when no thread has ended."""
    if not dead:
        return None
    what = "qnx-mac: a thread ended as GDB resumed the program, and GDB left the program stopped."
    if not live:
        return what + " No thread is left to resume it from: type \"kill\" or \"quit\" to end the session.\n"
    thread = stop_thread if stop_thread in live else live[0]
    return what + " To go on, type \"thread %d\", then \"continue\" (or the step you ran).\n" % thread


def late_trap_hint(thread):
    """The line for a stop at a breakpoint GDB had already removed."""
    return ("qnx-mac: thread %d stopped at a breakpoint that GDB had already removed: it trapped there as"
            " another thread stopped the program, and QNX reported it only now. Nothing is wrong with"
            " the program: type \"continue\" (or the step you ran) to go on.\n" % thread)


def _before_prompt():
    if _Watch.late_trap is not None:
        line = late_trap_hint(_Watch.late_trap)
        _Watch.late_trap = None
        gdb.write(line, gdb.STDERR)
        gdb.flush(gdb.STDERR)
        return
    if not _Watch.resumed:
        return
    # Once per resume: the prompts after this one stay as they are.
    _Watch.resumed = False
    try:
        threads = _threads()
    except gdb.error:
        return
    if threads is None:
        return
    line = hint(threads[0], threads[1], _Watch.stop_thread)
    if line:
        gdb.write(line, gdb.STDERR)
        gdb.flush(gdb.STDERR)


gdb.events.cont.connect(_on_cont)
gdb.events.stop.connect(_on_stop)
gdb.events.exited.connect(_on_exited)
gdb.events.before_prompt.connect(_before_prompt)
