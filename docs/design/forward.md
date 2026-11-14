# `qnx-mac vm forward`: reaching a QNX program's network service from the Mac

Status: **implemented** on 2026-11-14 (`libexec/qnx-mac/vm-forward.pl`, `vm forward` in `bin/qnx-mac`,
the MCP tools in `mcp/src/tools/forward.rs`). It was first built with QEMU's `hostfwd` through a QMP
socket, as decision 1 chose; the same day, after an audit measured that mechanism breaking browser
page loads, **the owner reversed decision 1 for `ssh -L` through the VM's own `sshd`**
([Reversed: `ssh -L`](#reversed-ssh--l-not-hostfwd-2026-11-14)). The rest of this document is the
design as first written, with notes where the reversal changed it. Size: **medium**.

A QNX program in the persistent VM can serve TCP, HTTP or WebSocket, but nothing on the Mac can reach
it: the VM's only open doors are SSH and, through SSH, the debugger. `qnx-mac vm forward` opens a
port on the Mac's `127.0.0.1` that leads to a port on QNX, keeps it across `vm stop` and `vm start`,
lists and removes it. A browser on the Mac then opens `http://127.0.0.1:8080/` and talks to the QNX
program. For the positioning system, that is how a dashboard on the Mac would show the QNX program's
position estimates.

The other direction, a QNX program reaching a service on the Mac, is closed on purpose today and
stays closed by default. [The reverse direction](#the-reverse-direction-qnx-to-the-mac) says what was
tested and proposes an opt-in.

## Contents

- [Reversed: `ssh -L`, not `hostfwd` (2026-11-14)](#reversed-ssh--l-not-hostfwd-2026-11-14)
- [What the first implementation found](#what-the-first-implementation-found)
- [Sources and labels](#sources-and-labels)
- [What exists already](#what-exists-already)
- [The spikes](#the-spikes)
- [SSH forwarding or QEMU's `hostfwd`](#ssh-forwarding-or-qemus-hostfwd)
- [The reverse direction: QNX to the Mac](#the-reverse-direction-qnx-to-the-mac)
- [Design](#design)
  - [Command line](#command-line)
  - [Choosing the host port](#choosing-the-host-port)
  - [Lifecycle](#lifecycle)
  - [JSON output](#json-output)
  - [The control socket](#the-control-socket)
  - [MCP tools](#mcp-tools)
- [Implementation](#implementation)
- [Tests](#tests)
- [Documentation changes](#documentation-changes)
- [Risks](#risks)
- [Decisions for the owner](#decisions-for-the-owner)
- [Not verified](#not-verified)

## Reversed: `ssh -L`, not `hostfwd` (2026-11-14)

**Why.** QEMU's user network (libslirp 4.9.7) listens on each forward's port with a backlog of one
(`netstat -Lan` shows `0/0/1`), so connections opened at the same moment are refused or reset. An
independent audit of the `hostfwd` implementation measured it on this Mac:

| Load, through `hostfwd` | Failed |
| --- | --- |
| 20 headless Chrome loads of a QNX page with 13 assets | 69 of 260 assets; 14 of the 20 loads broken |
| 2 `curl`s at once, 10 rounds | 10 of 20 |
| 4 at once, 10 rounds | 10 of 40 |
| 8 at once, 10 rounds | 19 of 80 |
| 16 at once, 10 rounds | 37 of 160 (`curl` 7, 55, 56) |

The same server through `ssh -L` with the VM's key failed 0 of 300 `curl`s and 0 of 260 assets. A
browser showing a dashboard, this feature's main use, opens connections exactly like that and
doesn't retry a failed asset, so the owner chose `ssh -L` on 2026-11-14.

**How it works now.**

- One ssh connection master per persistent VM: `ssh -N -o ControlMaster=yes -S control/fwd.sock`
  with qnx-mac's own options for the VM (`-F /dev/null`, the VM's key with `IdentitiesOnly`, no
  agent, its own known-hosts file, `BatchMode=yes`), plus `ControlPersist=no`,
  `ExitOnForwardFailure=yes`, `GatewayPorts=no` and keepalives (`ServerAliveInterval=10`,
  `ServerAliveCountMax=3`: a VM that stops answering is noticed within 30 s). The options that
  differ come first, since ssh takes the first value it is given. The master runs in a session of
  its own with no descriptor of the caller's (so not vm start's lock), and its log is
  `control/fwd.log`.
- Each forward is `ssh -S control/fwd.sock -O forward -L 127.0.0.1:<port>:127.0.0.1:<guest port>`
  and is removed with `-O cancel`. The Mac side is always given as `127.0.0.1`, never empty or `*`.
  On QNX it connects to `127.0.0.1`, so a server bound to `0.0.0.0` or `127.0.0.1` is reached (the
  old `0.0.0.0` advice is gone), and one bound only to QNX's network address `10.0.2.15` is not
  (tested: `curl` 56, and `add` warns).
- **The safeguard** against a forward reachable from the network is that bind, `-L 127.0.0.1:`,
  with `GatewayPorts` off. (The first version gave QNX's missing default route as the reason other
  addresses couldn't connect; the audit showed a QNX program, which runs as root, can add one.)
- **The control socket**, `control/fwd.sock`, relative to `$QNX_MAC_HOME/vm/persistent` (macOS's
  104-byte limit), in the mode-700 `control/` directory: whoever can connect to it can use the VM's
  SSH as root. `control/fwd.master` records the master's pid, start time, QEMU's pid and the SSH
  port; `control/fwd.active` the forwards asked of it, written before each is asked for (OpenSSH has
  no request that lists a master's forwards).
- **QMP is gone**: nothing needs `control/qmp.sock`, so `-qmp` and the QMP client were removed
  rather than leaving a socket that can stop the VM and read its memory. `-monitor none` and
  `restrict=on` stay.
- **What is true is checked, not assumed**: a forward is `active` only when the master answers
  `-O check` and `lsof -p <master>` shows it listening on `127.0.0.1:<port>`. (Not netstat: under
  the MCP server's end-to-end test, `netstat` listed no sockets and `netstat -s` counted 0 packets,
  while `lsof` saw the master's listener. The first version of this check failed every `add` there.
  The re-audit found the cause: macOS gives an empty `netstat`, with exit status 0, to any process
  forked from an **ad-hoc-signed** program and to everything below it, such as the locally built
  MCP server (cargo's linker signs it ad hoc), Homebrew's `python3` and a three-line clang program.
  A Developer-ID-signed or Apple program is not affected, nor is the ad-hoc program when it `exec`s
  netstat itself instead of forking; `env -i`, `setsid` and `ulimit` change nothing. Checked again
  on 2026-11-14: a clang-built fork-and-exec wrapper gets 0 lines from `netstat -anv -p tcp`, and
  359 when it execs netstat directly.) `rm` checks
  that the port closed (`ssh -O cancel` exits 0 even for a forward the master doesn't have, tested
  with OpenSSH 10.5p1), and fails, keeping the forward saved, if it didn't.

**Lifecycle choices.**

- `vm start` starts the master once SSH answers, when there are saved forwards, and applies them;
  with none, no master runs until an `add`. `vm stop` ends it (`-O exit`, then a signal to the
  recorded pid if it is still that process) before QEMU, so the ports close at once; `vm start`
  also ends any master of an earlier VM before it makes `control/` anew.
- `add`, `list` and `rm` with the VM running start a master if none answers: one that was killed,
  hung (`-O check` doesn't answer within 5 s), left a stale socket (connection refused), or belongs
  to an earlier VM counts as none and is ended. `list` then applies every saved forward that isn't
  open, and closes any the master has that aren't saved: it is the command that restores forwards,
  and so it isn't read-only (it can start a master and open ports; the MCP tool
  `qnx_vm_forward_list` has `readOnlyHint` false).
  `vm status` only reports: it takes no `forwards.lock`, and never starts, ends or signals a master
  or removes its files, so polling it as fast as an agent can doesn't disturb an `add` or a `vm start`
  beside it. (An earlier version ended a master that didn't match `fwd.master`, which is what a master
  being started looks like for a few milliseconds: with `vm status` polled in a loop, `add` after a
  killed master failed 4 times in 6 in the re-audit, 6 in 6 here; `forward-host.sh` now polls it
  while adding.) It waits 2 s at most for `-O check`; a forward whose master is gone is `failed`,
  with "the VM's SSH connection that carries the forwards has ended; qnx-mac vm forward list opens it
  again", and one whose master doesn't answer (stopped, say) with "... doesn't answer; qnx-mac vm
  forward list opens a new one", the master left as it is.
- `add` saves first, then asks ssh: an `add` killed in between leaves a saved forward that the next
  command applies. `rm` removes from the list first, then cancels: an `rm` killed in between leaves
  an open port that the next command closes, never a removed forward that comes back. A new
  forward that can't be opened isn't kept; `add` fails with the reason.
- **A VM started by an older qnx-mac just works**: only its SSH, key and state are needed. `add`
  makes `control/` (mode 700) if it is missing.
- When QEMU dies, its SSH connection closes and the master exits at once (tested with `kill -9`).

**Every path ends in one JSON object.** Each ssh call has a time limit (5 s for `-O check`, 2 s under
`vm status`, 10 s for
`-O forward` and `-O cancel`, 20 s for the master to come up, 15 s for QNX's `netstat`), and any error
underneath (ssh, netstat, a file) is caught and reported as `{"ok":false,"error":...}` with exit 1.
`forward-host.sh` covers a master that dies during an `add` and one that never answers.

**Measured through `ssh -L`** on 2026-11-14, QNX 8.0.0 in a persistent VM (QEMU 11.1.3, TCG, two
CPUs), OpenSSH 10.5p1, `tests/forward-probe.c` serving on QNX's `0.0.0.0`:

| Load | Result |
| --- | --- |
| 16 `curl`s at once, 10 rounds | 160 of 160 answered |
| 20 headless Chrome loads of `/page/13` (13 scripts and style sheets) | 260 of 260 assets loaded, every load whole |
| a page and its 13 assets, 14 at once (`curl --parallel`), 20 rounds | 280 of 280 |
| 32, then 64 connections opened together, each held 0.5 s | 32 of 32, 64 of 64 |
| an echo connection: 500 lines, then 130 s idle, then a line | 500 lines in 1.2 s; answered after the pause |
| 100 MB from QNX to the Mac, three times | 4.6 s each, about 22 MB/s |
| 200 requests one after another | 4.1 s (about 21 ms each, `curl`'s own start included) |
| `rm` with an echo connection open | the open connection still echoes; a new `curl` is refused (7) |
| `curl http://localhost:<port>/` | answered (`curl` tries `::1`, then `127.0.0.1`) |
| servers on QNX's `0.0.0.0`, `127.0.0.1`, `10.0.2.15` | answered, answered, `curl` 56 with `add`'s warning |
| the master `kill -9`ed; then `SIGSTOP`ped | `vm status` says failed; `list` restores every forward (the stopped one is found in 14 s) |
| QEMU `kill -9`ed | the master exits with it, the ports close, `list` says waiting, `vm start` applies them again |

For comparison, the audit timed 200 sequential requests at 1.84 s through `hostfwd` and 2.64 s
through `ssh -L`; bulk throughput through `hostfwd` wasn't measured. `ssh -L` costs some speed per
request and an ssh process per VM; it gains every connection.

**Limits that remain**: forwards listen on IPv4's `127.0.0.1` only (a client that tries `::1` first,
as `curl http://localhost:...` does, falls back to it); TCP only; a server bound to `10.0.2.15` only
isn't reached.

## What the first implementation found

These are the `hostfwd` implementation's findings, kept for the record; the reversal above changes
some of them, as noted.

Tested on 2026-11-14 on this Mac (macOS 27.2, QEMU 11.1.3 with libslirp 4.9.7) against QNX 8.0.0 in a
persistent VM under a scratch `QNX_MAC_HOME`, with `tests/forward-probe.c` serving on QNX.

- **`--address` is dropped.** With `--address 0.0.0.0`, `curl` through the Mac's own LAN address
  (`192.168.40.136`) was accepted by QEMU and then timed out (exit 28), while `127.0.0.1` answered.
  `tcpdump -i vtnet0` on QNX showed the SYNs from `192.168.40.136` arriving and no SYN-ACK leaving:
  QEMU passes the client's real address to the guest (only loopback is shown as `10.0.2.2`), and
  QNX in qnx-mac's image has no default route, only `10.0.0.0/8`, so it can't answer. With a
  temporary `route add default 10.0.2.2` in the VM, the same request was answered, `restrict=on`
  still set: the 2017 report ([launchpad #1696746](https://bugs.launchpad.net/qemu/+bug/1696746))
  doesn't hold in QEMU 11.1.3, and the obstacle is the image's routing. Making `--address` work would
  mean a default route in the image, which changes what every outbound connection on QNX does; that
  wasn't asked for, so a forward always listens on `127.0.0.1` and `--address` is refused with the
  reason. Another machine wasn't tried (none reachable). *Under `ssh -L` the route no longer matters
  (ssh makes the connection on QNX), and the audit showed a QNX program can add a default route
  anyway: what keeps a forward off the network is its bind to `127.0.0.1` on the Mac. `--address`
  stays refused.*
- **Concurrent connections**: libslirp listens on a forward's port with a backlog of one (`netstat
  -Lan` on the Mac shows `0/0/1` for every forward and for the SSH port). Connections opened at the
  same instant overflow it: of 16 requests made 4 at a time, 7 were reset (`curl` 55 or 56), and
  `tcpdump` on QNX saw only the other 9 SYNs; 6 at once (three rounds) lost 4 of 18, refused (`curl`
  7) or reset; even 2 at once lost 2 of 6. The same 8 and 32 requests at once through `ssh -L` all
  succeeded. Connections opened 50 ms apart are fine:
  32 open at once, each held 4 s, all answered; 200 requests 50 at a time took 1.1 s. A browser,
  which opens several connections to one host together, may see one fail. *This was first
  documented rather than worked around; the audit then showed it breaks most browser page loads,
  and it is why decision 1 was reversed.*
- **A long-lived connection** (an echo session, as a WebSocket is) carried 200 lines in 0.24 s, then
  a line after 65 s idle. `rm` keeps open connections open and refuses new ones at once. (Through
  `ssh -L`: 500 lines, then a line after 130 s idle.)
- **IPv6 is unsupported**: `hostfwd_add net0 tcp:[::1]:47082-:8080` gives "Invalid host forwarding
  rule ... (Bad host address)" in QEMU 11.1.3. (Through `ssh -L`, forwards still listen on
  `127.0.0.1` only.)
- **QNX's `netstat -an -f inet`** prints `tcp4` and `*.8080` for a listener on any address,
  `127.0.0.1.9090` for a loopback one; `add` parses that.
- **`vm_forward_port`** had no caller but its own test in `tests/run-host.sh`; it is removed.
- **JSON**, in addition to the design's: `add` has `already` (the same forward added again is a
  no-op that says so; `--host-port 0` too, since the audit found two identical MCP calls with
  `host_port: 0` made two forwards) and `warnings`; `list` and `rm` have `warnings` (under `ssh -L`,
  a line of the saved list that was ignored); `list`'s `vm` is `stopped`, `starting`, `running` or
  `stopping`; a removed forward's `state` is `removed`; a failure has `warnings` too. `extra` is,
  under `ssh -L`, a forward the master has that isn't saved and whose cancel failed; a saved
  forward that isn't open while the VM runs is `failed` with the reason.
- **Ports**: `add` checks a port on the Mac against every listener on `127.0.0.1` or on all
  addresses, then with a bind. *First with `lsof`, which without root doesn't show other users'
  listeners (audit finding F); now with `netstat -anv -p tcp` as well, which shows every user's, with
  its pid and command, where macOS lets it (see above).* A bind with `SO_REUSEADDR` succeeds beside
  another listener on `*`, and ssh binds that way, so only netstat catches another user's listener on
  `*` for sure. A netstat that lists no sockets at all is therefore taken as "unknown", not as "no
  listeners": the port is still checked with lsof (this user's listeners) and a bind (another user's
  on `127.0.0.1` gives `EADDRINUSE`, tested with root's), and `add`, `list` and `vm start` warn that
  another user's listener on the port can't be ruled out. A port below 1024 is refused by macOS with
  "Permission denied", which `add` reports as such.
- **The saved list** is read strictly: a line with another address (`0.0.0.0`), protocol or a bad
  port is ignored with a warning and never applied.

## Sources and labels

- **[tested]**: run on 2026-11-12 on this Mac (macOS 27.2.1, QEMU 11.1.3, OpenSSH 10.5p1, Perl
  5.34.1), with qnx-mac at `ad2be77` and QNX 8.0.0 (`2026/06/05-16:21:14EDT`) in a persistent VM under
  a scratch `QNX_MAC_HOME`. For the spikes, a scratch copy of `bin/qnx-mac` started QEMU with a QMP
  and an HMP monitor socket, and with `restrict=` and extra `-netdev` options from the environment;
  the repository's `bin/qnx-mac` was not changed. Commands are given.
- **[docs]**: QEMU's documentation of `-netdev user` (`restrict`, `hostfwd`, `guestfwd`), in
  [docs/system/invocation](https://www.qemu.org/docs/master/system/invocation.html) and
  `docs/system/devices/net.rst` (read 2026-11-12; Homebrew's QEMU 11.1.3 ships no documentation), whose
  `restrict` entry says the guest "will be isolated" and that the option "does not affect any
  explicitly set forwarding rules"; and the HMP command list (`help` in the monitor, which printed the
  `hostfwd_add` and `hostfwd_remove` syntax quoted below [tested]); `sshd_config(5)` and `ssh(1)` of
  OpenSSH 10.5.
- **[untested]**: designed, not run.

The spike's QNX program is [spikes/netserve.c](spikes/netserve.c): `netserve serve <tcp port> [<udp
port>] [<address>]` answers HTTP and echoes UDP; `netserve get <address> <port>` makes one request.

## What exists already

[tested, read from `bin/qnx-mac`]

- The persistent VM's QEMU has `-netdev user,id=net0,restrict=on,hostfwd=tcp:127.0.0.1:<port>-:22`
  and `-monitor none`. The one-shot boot has the same network without the SSH forward.
- QNX's `sshd` runs with `-o AllowTcpForwarding=local`, so `ssh -L` and `ssh -W` (which `qnx-mac
  debug` uses for `pdebug`) work and `ssh -R` doesn't.
- `vm_forward_port <guest port>` in `bin/qnx-mac` starts `ssh -N -L 127.0.0.1:<free port>:127.0.0.1:<guest
  port>` in the background and prints the local port and ssh's pid. Nothing calls it.
- The guest is `10.0.2.15` on `vtnet0`, with a route to `10.0.0.0/8` and no default route
  (`netstat -rn` in the VM) [tested].
- README ("Running programs", "The persistent VM") says the network is isolated: a program can use
  `127.0.0.1` but can't reach the Mac or the internet.

## The spikes

All against `netserve` in the persistent VM, started from `vm shell` as
`/data/netserve serve 8080 8081 0.0.0.0 &` and `/data/netserve serve 9090 0 127.0.0.1 &`. Every Mac
port was checked free with `lsof` first, and every listener bound only `127.0.0.1`.

**SSH `-L`** (`vm_forward_port`, by sourcing `bin/qnx-mac`) [tested]:

```sh
source bin/qnx-mac; vm_forward_port 8080       # 53436 75194
curl -s http://127.0.0.1:53436/                 # hello from QNX, request 1 (78 bytes)   10 ms
```

- A service bound to QNX's `127.0.0.1` (port 9090) is reached too: sshd connects from inside QNX.
- 50 requests in a row: 0.65 s.
- A forward to a QNX port nobody listens on still listens on the Mac; `curl` connects and gets a
  reset (curl exit 56). The ssh process stays up.
- Killing the ssh closes the Mac port at once.
- Killing QEMU with `kill -9`: the ssh exited within 0.5 s (its connection to QEMU's port 22 forward
  was reset), and the Mac port closed.

**QEMU `hostfwd_add`**, sent as HMP through QMP's `human-monitor-command` (the spike's
[qmp.pl](#implementation) client) and through the HMP socket [tested]:

```text
hostfwd_add net0 tcp:127.0.0.1:18080-:8080   => {"return": ""}
curl -s http://127.0.0.1:18080/               => hello from QNX, request 53 (78 bytes)   1.8 ms
hostfwd_add net0 tcp:127.0.0.1:18080-:8080   => {"return": "Could not set up host forwarding rule 'tcp:127.0.0.1:18080-:8080'\r\n"}   (already there)
hostfwd_add net0 tcp:127.0.0.1:18083-:8080   => the same text, with 18083 held by another Mac process
hostfwd_add nosuch tcp:127.0.0.1:18080-:8080 => {"return": "unrecognized netdev id 'nosuch'\r\n"}
hostfwd_add net0 tcp:127.0.0.1:0-:8080       => {"return": ""}   (QEMU picks a port: 53572 in "info usernet")
hostfwd_remove net0 tcp:127.0.0.1:18080      => "host forwarding rule for tcp:127.0.0.1:18080 removed"
hostfwd_remove net0 tcp:127.0.0.1:18080      => "host forwarding rule for tcp:127.0.0.1:18080 not found"
```

- 50 requests in a row: 0.46 s.
- **A service bound to QNX's `127.0.0.1` is not reached**: QEMU delivers to `10.0.2.15`, so curl gets
  a reset (exit 56). `netserve` bound to `0.0.0.0` is reached.
- Errors are not QMP errors: every command "succeeds", and the failure is text in `return`. `info
  usernet` lists the rules as `TCP[HOST_FORWARD]` and `UDP[HOST_FORWARD]` rows with the Mac address
  and port and the guest address and port, which is how a picked port is read back.
- HMP over its own socket echoes every character as it is typed, with escape sequences; QMP's
  `human-monitor-command` returns clean text, so the design uses QMP.
- The rules die with QEMU (nothing to clean up) and are not there after `vm start`.

**UDP** [tested]:

- With `restrict=on` (today's setting), `hostfwd_add net0 udp:127.0.0.1:18081-:8081` is accepted
  and a datagram from the Mac reaches the guest, but the reply never comes back. `tcpdump -n -i
  vtnet0 udp` on QNX showed both: `10.0.2.2.58569 > 10.0.2.15.8081` and `10.0.2.15.8081 >
  10.0.2.2.58569`. QEMU drops the guest's reply. QEMU documents `restrict=on` as isolating the guest
  from the host and the outside, explicit forwarding rules aside [docs]; that TCP replies pass and
  UDP replies don't is what the spike shows, not something the documentation says.
- With `restrict=off` (a VM started with it), three datagrams came back, `ping-udp-1` to `-3`.

So UDP forwarding needs `restrict=off`, which also opens the Mac and the internet to the guest
([below](#the-reverse-direction-qnx-to-the-mac)).

## SSH forwarding or QEMU's `hostfwd`

| | SSH `-L` | QEMU `hostfwd` through QMP |
| --- | --- | --- |
| A QNX service bound to `127.0.0.1` | reached [tested] | **not reached** [tested] |
| A QNX service bound to `0.0.0.0` | reached [tested] | reached [tested] |
| UDP | no (TCP only) [docs] | only with `restrict=off` [tested] |
| Speed | 50 requests in 0.65 s [tested] | 0.46 s [tested]; no encryption in the emulated guest |
| Process on the Mac | one `ssh` per forward, which can die and then needs restarting | none: the rule lives in QEMU |
| VM crash | ssh exits within 0.5 s [tested] | the rules go with QEMU [tested] |
| `vm stop`, `vm start` | ssh exits; must be started again | rules gone; must be added again |
| Cleanup if qnx-mac is killed | an orphan ssh holds the Mac port until the VM stops | nothing to clean up |
| Picking a free port | qnx-mac picks one, with a race before ssh binds it | QEMU binds port 0 and says which [tested] |
| A taken port | ssh fails (`ExitOnForwardFailure`) | `Could not set up host forwarding rule` [tested] |
| QEMU command line | unchanged | needs a QMP socket (`-qmp unix:...`) |
| Image fingerprint | unchanged | unchanged (QEMU options aren't part of it) |
| QNX side | `sshd` with `AllowTcpForwarding=local` (today's) | nothing |
| Connections opened at the same moment | all answered (audit and 2026-11-14, [above](#reversed-ssh--l-not-hostfwd-2026-11-14)) | refused or reset: backlog of one |

*Decided first for `hostfwd`, then reversed for `ssh -L`, one master per VM rather than one ssh per
forward ([above](#reversed-ssh--l-not-hostfwd-2026-11-14)). The original recommendation:*

**Recommendation: `hostfwd` through a QMP socket** for TCP. It has no process to supervise, so a
forward can't half-die, and its lifetime is exactly QEMU's. The one thing it can't do, reach a
service bound to QNX's loopback, is checked and explained at `add` time (a server that should be
reachable from outside binds `0.0.0.0` on any system), and `--via ssh` could be added later if
someone needs it ([decision 2](#decisions-for-the-owner)). UDP stays out until the owner decides on
`restrict` ([decision 3](#decisions-for-the-owner)).

## The reverse direction: QNX to the Mac

QEMU's user network gives the guest a gateway, `10.0.2.2`, that stands for the Mac's own loopback
[docs]. [tested], with a Mac HTTP service on `127.0.0.1:18090`
([spikes/machttp.pl](spikes/machttp.pl)):

| Setup | `netserve get ...` on QNX | Result |
| --- | --- | --- |
| `restrict=on` (today) | `10.0.2.2 18090` | `connect: Connection refused` |
| `restrict=off` | `10.0.2.2 18090` | `hello from the Mac, request 4 from 127.0.0.1` |
| `restrict=on` plus `guestfwd=tcp:10.0.2.100:80-cmd:nc 127.0.0.1 18090` at QEMU's start | `10.0.2.100 80` | answered, twice in a row (QEMU starts one `nc` per connection) |
| `restrict=on`, `ssh -R 127.0.0.1:5000:127.0.0.1:18091` | `127.0.0.1 5000` | refused by today's `sshd` (`AllowTcpForwarding=local`: "remote port forwarding failed for listen port 5000") |
| the same, through a second `sshd` started with `-o AllowTcpForwarding=yes` on port 2222 (reached by `hostfwd_add`) | `127.0.0.1 5000` | `hello from the Mac, request 1 from 127.0.0.1`; `10.0.2.15 5000` refused (`GatewayPorts` is off) |

Notes [tested]: with `ssh -R` and the Mac service down, QNX's `connect` succeeds and the read ends
at once (ssh accepts first, then can't connect). After the ssh is killed, QNX gets `Connection
refused`.

What each costs:

- **`restrict=off`** lets every QNX program reach every service on the Mac's loopback (databases,
  other VMs' SSH, Docker's API if it listens there), the Mac's LAN and the internet. Too much for a
  default: QNX programs run as root, and some are written by coding agents.
- **`guestfwd`** keeps `restrict=on`, but the rules are fixed when QEMU starts (there is no
  `guestfwd_add` in HMP [tested: `help`]), each connection starts a process on the Mac, and the QNX
  program connects to a made-up address (`10.0.2.100`).
- **`ssh -R`** keeps `restrict=on`, is added and removed at any time, listens only on QNX's loopback,
  and the QNX program uses `127.0.0.1:<port>` as it would on a Mac. It needs `AllowTcpForwarding=yes`
  in qnx-mac's `sshd` line (a snippet change, so the image is rebuilt once), and one `ssh` process
  per reverse forward, supervised.

**Recommendation:** document now that QNX programs can't reach the Mac (README, SKILL.md), and that
`10.0.2.2` is the Mac only with `restrict=off`, which qnx-mac doesn't use. Then, as a second step and
only if the owner wants it ([decision 4](#decisions-for-the-owner)), `vm forward add --reverse` with
`ssh -R`, designed [below](#reverse-forwards-second-step).

## Design

### Command line

```text
qnx-mac vm forward add [--json] [--host-port <port>] <guest port>
qnx-mac vm forward list [--json]
qnx-mac vm forward rm [--json] <host port>... | --all
```

- `add` forwards TCP from `<address>:<host port>` on the Mac to `<guest port>` on QNX, now if the VM
  is running, and on every later `vm start` until it is removed. It prints the URL:

  ```text
  qnx-mac: forwarding 127.0.0.1:8080 on the Mac to port 8080 on QNX: http://127.0.0.1:8080/
  ```

- Before adding, `add` asks QNX who listens on the guest port (`netstat -an -f inet` over SSH, one
  round trip) and warns, without failing, when nothing does yet ("nothing listens on port 8080 on QNX
  yet; the forward is ready for when something does") or, under `ssh -L`, when the listener is bound
  to an address a forward can't reach, such as `10.0.2.15` ("... a forward connects to 127.0.0.1 on
  QNX, so bind the program to 0.0.0.0 (INADDR_ANY) or 127.0.0.1"). (With `hostfwd` it was a
  listener on `127.0.0.1`.)
- ~~`--address`~~: dropped ([above](#what-the-first-implementation-found)); a forward always listens on
  `127.0.0.1`.
- `list` shows each forward and whether it is active (open now), waiting (VM not running) or failed
  (with the reason); with the VM running it first applies again what isn't open.
- `rm` takes host ports. `--all` removes every forward.
- The VM needn't be running for `add`, `list` or `rm`: they edit the saved list, and apply it when it is.
- Exit status: 0; 1 when it couldn't (a taken port, ssh refusing or not answering, an `rm` whose port
  stayed open); 2 for a usage error, as the other `vm` commands. A VM started by an older qnx-mac
  is no error: under `ssh -L` its forwards apply (under `hostfwd`, `add` saved the forward, exited 0
  and warned to restart the VM).
- `vm status` and `vm start` report the forwards ([JSON](#json-output)). `vm start` succeeds even if a
  forward fails, and says so on standard error: the VM is still useful.

Protocol: TCP only at first. A `--udp` flag comes with [decision 3](#decisions-for-the-owner).

### Choosing the host port

- Default: the same number as the guest port, when it is 1024 or above, so that `8080` on QNX is
  `8080` on the Mac and a bookmark keeps working across restarts.
- A guest port below 1024 (HTTP on 80) has no same-numbered default: macOS refuses ports below 1024
  to an ordinary user even on `127.0.0.1` (binding `127.0.0.1:81` as uid 501: "Permission denied"
  [tested]). qnx-mac then picks a free port (under `hostfwd`, QEMU did), prints it, and saves it, so
  the next `vm start` asks for the same one.
- `--host-port <n>` names one; `--host-port 0` asks for any free one.
- If the chosen port is taken, `add` fails and names the holder (from `netstat -anv -p tcp`, which
  shows every user's listeners, and `lsof`), suggesting `--host-port`. It never moves to another port by itself, which would
  break whatever expected the first.
- Two forwards can't share a host port. Two forwards may lead to the same guest port.

### Lifecycle

*As built under `ssh -L`, the [reversal](#reversed-ssh--l-not-hostfwd-2026-11-14) gives the
lifecycle; this table is the `hostfwd` design.*

The saved list, `$QNX_MAC_HOME/vm/persistent/forwards`, is what the user asked for; QEMU's rules are
what is active. One forward per line, `key=value` words like the state file:
`proto=tcp address=127.0.0.1 host_port=8080 guest_port=8080 created=<epoch>`. Writes take
`forwards.lock` (flock) and replace the file atomically.

| Event | What happens |
| --- | --- |
| `add`, VM running | saved, then `hostfwd_add`; if that fails, nothing is saved and `add` fails |
| `add`, VM stopped | saved as waiting; applied at the next `vm start` |
| `rm` | `hostfwd_remove` if the VM is running, then removed from the list |
| `vm start` | after SSH answers, every saved forward is added; one whose port is taken is `failed` with the reason, the others still apply |
| `vm stop` | QEMU's rules go with it; the list stays |
| QEMU crashes or is killed | the same: the rules go with QEMU at once [tested], and the Mac ports close; `list` says waiting |
| `vm start` after a crash | applies the list again |
| qnx-mac killed during `add` | either QEMU has the rule or not; `list` compares the two and reports the difference (`active`, `waiting`, or `extra` for a rule QEMU has that the list doesn't), and `add`/`rm` fix it |
| A one-shot `run` | no forwards: they belong to the persistent VM |

There is no forwarding process, so "the forwarding process dying" can't happen with `hostfwd`. With
`ssh -R` ([second step](#reverse-forwards-second-step)) it can, and the helper restarts it.

### JSON output

`vm forward add --json`:

```json
{"ok":true,"forward":{"proto":"tcp","address":"127.0.0.1","host_port":8080,"guest_port":8080,
 "state":"active","url":"http://127.0.0.1:8080/","error":null},
 "guest_listener":"0.0.0.0","warnings":[]}
```

- `state`: `active`, `waiting` (VM not running) or `failed` (with `error`).
- `url` is `http://<address>:<port>/`, a convenience: the forward carries any TCP.
- `guest_listener`: the address the QNX listener is bound to (`0.0.0.0`, `127.0.0.1`, another), or
  null when nothing listens or the VM isn't running.
- On failure: `{"ok":false,"error":"..."}` and exit 1, with `holder` (`{"pid":..,"command":".."}`) when
  the port is taken by a process netstat names.

`vm forward list --json`: `{"ok":true,"vm":"running","forwards":[<forward>...],"extra":[...]}`.
`vm forward rm --json`: `{"ok":true,"removed":[<forward>...]}`; removing a port that isn't forwarded
is an error naming it.

`vm start --json` and `vm status --json` gain `"forwards":[<forward>...]`, as they gained
`serial_ports` (fields added, none renamed).

### The control socket

*Under `ssh -L` this is the ssh master's control socket, `control/fwd.sock`, in the same mode-700
`control/` directory, and there is no QMP socket ([reversal](#reversed-ssh--l-not-hostfwd-2026-11-14)).
The `hostfwd` design:*

- `vm_start_qemu` adds `-qmp unix:control/qmp.sock,server=on,wait=off`, relative to
  `$QNX_MAC_HOME/vm/persistent` like the serial sockets (macOS limits socket paths to 104 bytes; the
  spike's scratch home was 128 characters long and the relative path worked [tested]).
- `control/` is created with mode 700 at each start, like `serial/`: the QMP socket can stop the VM,
  read its memory and change its devices, and `vm/persistent` itself is mode 755 [tested: `stat`].
- `-monitor none` stays: no HMP socket.
- A VM started by an older qnx-mac has no socket: `add` then saves the forward and says "this VM was
  started by an older qnx-mac; restart it to apply forwards: qnx-mac vm stop && qnx-mac vm start".
- One QMP client at a time: a QMP socket serves one connection, so the helper holds `control/qmp.lock`
  (flock) while it talks. Commands take milliseconds.
- The socket is also the natural way to [add more later](#risks) (a clean `quit` for `vm stop`, the
  serial ports' state), which this design doesn't do.

### MCP tools

Following [docs/mcp.md](../mcp.md): quick commands, not jobs; the types in a new
`mcp/src/forward.rs`, goldens `forward-*.json` from the real `bin/qnx-mac`.

| Tool | Calls | Input | Output |
| --- | --- | --- | --- |
| `qnx_vm_forward_add` | `vm forward add --json` | `guest_port` (1 to 65535), `host_port?` (0, or 1024 to 65535) | `add`'s object |
| `qnx_vm_forward_list` | `vm forward list --json` | none | `list`'s object |
| `qnx_vm_forward_remove` | `vm forward rm --json` | exactly one of `host_ports` (1 to 64) or `all: true` | `rm`'s object |

- No `address`: the server always forwards to `127.0.0.1`. Exposing a root program to the LAN is the
  person's call, at a terminal.
- Not opt-in: a forward only opens a port on the Mac's loopback to a program the model could already
  run, and `qnx_run` already lets it run anything on QNX. `openWorldHint` false. This differs from
  `vm shell` (`--allow-vm-shell`), which hands out a root shell, and from the serial tools, which
  touch hardware ([decision 5](#decisions-for-the-owner)).
- `qnx_vm_start` and `qnx_status` gain the `forwards` array.
- A reverse forward, if built, is opt-in (`--allow-host-access`): it lets programs the model writes
  reach the person's own services.

### Reverse forwards (second step)

Only with [decision 4](#decisions-for-the-owner). [untested as designed; the mechanism is tested
above]

```text
qnx-mac vm forward add --reverse [--guest-port <port>] <mac port>
```

- QNX's `127.0.0.1:<guest port>` (default: the Mac port's number) leads to the Mac's
  `127.0.0.1:<mac port>`. Saved in the same list with `direction=to-mac`.
- qnx-mac's `sshd` line changes `AllowTcpForwarding=local` to `yes`, keeping `GatewayPorts` off so
  that remote forwards listen only on QNX's loopback [tested: `10.0.2.15:5000` refused]. The image is
  rebuilt once, as for any snippet change.
- One `ssh -N -R` per reverse forward, run by a small Perl helper (`libexec/qnx-mac/forward-helper.pl`)
  that holds `forwards/<id>.lock` like a serial port's helper, restarts ssh with a back-off while the
  VM is running, and exits when the VM stops (QEMU's pid and start time, as `vm_health` checks).
  `vm stop` stops the helpers first, as it does the serial helpers.

## Implementation

*As built: `libexec/qnx-mac/vm-forward.pl` keeps the saved list, starts and checks the ssh master,
asks it for forwards and checks the Mac's listeners with `netstat -anv` and `lsof`; `bin/qnx-mac` passes it the
VM's state and `vm_ssh_options`, runs `apply` in `vm start`, `stop` in `vm start` and `vm stop`, and
`status` in `vm status`. `vm_forward_port` is removed (no caller). The `hostfwd` plan:*

- `libexec/qnx-mac/vm-forward.pl`: the QMP client (Perl core modules: `IO::Socket::UNIX`,
  `JSON::PP`), the saved list, `add`/`list`/`rm`/`apply`, and the JSON. The spike's client, below,
  greets, sends `qmp_capabilities`, then one `human-monitor-command` per
  command, and skips QMP events while waiting for `return` or `error`.
- `bin/qnx-mac`: `vm forward` dispatch (like `vm serial`), `-qmp` and `control/` in `vm_start_qemu`,
  `apply` after SSH answers in `vm_start`, `forwards` in `vm_print_status`, usage text.
- `vm_forward_port` stays for `debug` (it is unused today; it could go).
- MCP: `forward.rs`, three tools, goldens, `docs/mcp.md`.

The spike's QMP client (kept here, not in [spikes/](spikes/), since it is a dozen lines):

```perl
use IO::Socket::UNIX;
my $s = IO::Socket::UNIX->new(Peer => shift) or die "connect: $!";
<$s>;                                             # greeting
print $s qq({"execute":"qmp_capabilities"}\n); <$s>;
for my $c (@ARGV) {
  (my $q = $c) =~ s/(["\\])/\\$1/g;
  print $s qq({"execute":"human-monitor-command","arguments":{"command-line":"$q"}}\n);
  my $r; while (defined($r = <$s>)) { last if $r =~ /"return"|"error"/ }
  print "$c => $r";
}
```

## Tests

*As built: `tests/forward-host.sh` (155 checks) with `tests/fake-ssh-master`, a fake ssh master that
really listens and relays and can be made to die, hang, refuse a forward or ignore a cancel (and,
since the re-audit, `vm status` polled in two loops while adds start masters, a stopped master
under `vm status`, Ctrl-C to an add's process group, a netstat that prints nothing, and lsof failing
under `vm status --json`);
`tests/vm-tests.sh` on real QNX (servers on `0.0.0.0`, `127.0.0.1` and `10.0.2.15`; 32 connections
opened together and 16 at once in 5 rounds; a long-lived connection; a killed master; `vm stop` and
`vm start`; `rm`; QNX still unable to reach the Mac), whose EXIT trap removes the forwards it added;
and the MCP tests. The `hostfwd` plan:*

On the host, in `tests/run-host.sh` or a new `tests/forward-host.sh` [untested]:

- A fake QEMU (extending `tests/fake-serial-qemu`) that serves a QMP socket and implements
  `hostfwd_add`, `hostfwd_remove` and `info usernet` by really listening on `127.0.0.1` and relaying
  to a local "guest" server, so that `curl` through a forward works with no QNX.
- `add` with the VM running, stopped, and started by an older qnx-mac (no socket): JSON, exit status,
  the saved list.
- A taken host port: exit 1, `holder`, nothing saved.
- A guest port below 1024: a picked port, read back and saved; the same port asked for at the next
  start.
- `vm stop` keeps the list; `vm start` applies it; one taken port makes that forward `failed` and the
  others active, and `vm start` still succeeds.
- QEMU killed: `list` says waiting; the Mac port is closed.
- `rm` of an unknown port; `rm --all`; `--address 0.0.0.0` warns.
- The `control/` directory is mode 700 and the socket path is relative (a long `QNX_MAC_HOME`, as the
  serial tests use).
- Each case fails without the change (the AGENTS.md rule), checked by running it against today's code.

On QNX, in `tests/vm-tests.sh` [untested]:

- A test program (a `serve` mode added to `tests/sockets.c`, or `netserve.c` moved to `tests/`) on
  `0.0.0.0:<port>`; `vm forward add`; `curl` from the Mac gets its reply; `add`'s warning for a
  listener on `127.0.0.1`; `vm stop`/`vm start` and `curl` again; `rm` and `curl` fails.
- `sockets.c`'s existing check that the network stays closed still passes (QNX can't reach
  `10.0.2.2`).

MCP: the three tools against the fake qnx-mac, goldens from the real one, and one end-to-end case in
`mcp/tests/e2e.rs` (forward, then fetch from the test).

## Documentation changes

- `README.md`: a row in Commands for `vm forward add|list|rm`; in "The persistent VM", a
  "Reaching a QNX program from the Mac" subsection (bind `0.0.0.0`, ports below 1024, lifecycle);
  "Running programs" keeps "the network is isolated" and adds that QNX programs can't reach the Mac
  (`10.0.2.2` refuses) and that forwards go the other way only.
- `skills/qnx-mac/SKILL.md`: the command, the bind rule, and that the Mac isn't reachable from QNX.
- `AGENTS.md`: `vm-forward.pl` in the table; in "Changing behaviour", the saved list's format, that
  forwards bind `127.0.0.1` unless `--address`, that the QMP socket lives in mode-700 `control/`, and
  that `restrict=on` stays.
- `docs/mcp.md`: the three tools.
- Usage text in `bin/qnx-mac`.

## Risks

*Under `ssh -L`:* the master is a process, which can die or hang; every command checks it and
`list` restores it, and `vm status` says when it is gone. OpenSSH's control protocol has no request
that lists a master's forwards, so qnx-mac records what it asked for and checks `netstat`. `ssh -O
cancel` exits 0 for a forward the master doesn't have, so `rm` checks the port. *The `hostfwd`
risks, as written:*

- **`hostfwd_add` is an HMP command**, reached through `human-monitor-command`, whose output is text
  meant for people. A QEMU release could change the wording ("Could not set up host forwarding
  rule"); the helper should treat any non-empty `return` from `hostfwd_add` as a failure and quote
  it, and `info usernet` parsing is checked by the fake QEMU tests and the real ones. Whether QEMU
  plans to deprecate `hostfwd_add` wasn't checked [untested]; `vm-tests.sh` run against each new
  QEMU would catch its removal.
- Services bound to `127.0.0.1` on QNX aren't reachable; the `add` check makes this visible.
- The QMP socket is a new, powerful door into the VM; mode 700 on `control/` is the guard.
- UDP needs a change of `restrict` that is a security decision, not an implementation detail.

## Decisions for the owner

1. **Mechanism:** QEMU `hostfwd` through a QMP socket (recommended), or SSH `-L` processes.
   *Chosen first as recommended; reversed by the owner on 2026-11-14 for `ssh -L` through one master
   per VM, after the audit's browser and parallel `curl` measurements
   ([above](#reversed-ssh--l-not-hostfwd-2026-11-14)).*
2. **Loopback-bound QNX services:** explain at `add` time (recommended), or also offer `--via ssh`.
3. **UDP:** leave it out (recommended), or allow `restrict=off` as a `vm start --open-network`
   option that also opens the Mac and the internet to QNX.
4. **QNX to the Mac:** document that it is closed (recommended now), and later `--reverse` through
   `ssh -R` (needs `AllowTcpForwarding=yes`, one image rebuild); or `guestfwd` slots; or nothing.
5. **MCP:** forward tools listed by default, loopback only (recommended), or behind an opt-in flag.

## Not verified

Settled by the implementation ([above](#what-the-first-implementation-found)) and the reversal
([above](#reversed-ssh--l-not-hostfwd-2026-11-14)): the commands, list and JSON; many connections
at once (through `ssh -L`, with a real browser); a long-lived connection; bulk throughput; IPv6
(unsupported); `--address` (dropped). Still not tried: a connection from another machine (none was
reachable, and nothing opens a forward to one), and another user's listener on the Mac (simulated in
`forward-host.sh` by adding a line to netstat's output). The list as it stood before:

- The design's commands, the saved list and the JSON: designed, not built.
- WebSocket: not tried; it is TCP, as HTTP is, and both mechanisms carry any TCP.
- Many concurrent connections through `hostfwd` (only sequential requests were timed).
- `guestfwd` with a `tcp:` chardev target (documented to hold one connection); only `cmd:` was run.
  (Still not run: the reverse direction stays closed.)
- IPv6 forwards (`::1`): not tried.
- `--address 0.0.0.0` reached from another machine: not tried. A QEMU bug report from 2017
  ([launchpad #1696746](https://bugs.launchpad.net/qemu/+bug/1696746), QEMU 2.8, expired unfixed)
  says that with `restrict=on` a forwarded port answers only the host itself; if that still holds,
  `--address` is pointless and should be dropped.
