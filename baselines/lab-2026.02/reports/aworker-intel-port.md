# Evidence report: A-worker on the Intel/AMD64 BSC node baseline (lab-2026.02)

Date 2026-12-14. Scope: osmo-bsc + A-worker on the Intel node only. Nothing of the ARM64 / LX2160A chain was looked at
or changed.

## Where the port lives

* Branch `aworker/lab-1.14.0` in `_work/osmo-bsc-aworker` (an ignored clone of `apps/osmo-bsc`; the submodule's
  branch `a-worker-pool` at `887958237`, its checkout and its untracked files are unchanged).
* The A-worker history (59 commits, `1.15.0..887958237`) replayed onto tag **1.14.0**, then the port commits below.
  Replay check: all 101 files that only A-worker changes are byte-identical to `887958237`; in the 3 files upstream
  also changed (`configure.ac`, `lb.c`, `osmo_bsc_main.c`) A-worker's own change lines are identical, except one
  dropped line that touches `handle_pcstate_ind()`, which exists only in 1.15.0.
* Build against the baseline: `./gsm --profile lab-amd64 build --check --with osmo-bsc=_work/osmo-bsc-aworker@<ref>`.

| Commit | Change |
|---|---|
| `b990638b4` | `close_range()`: syscall by number (436), `/proc/self/fd` fallback; tests use a portable helper |
| `f8d309745` | fencing without pidfds: pid + start time identity (kernel < 5.3); pidfd syscalls by number |
| `9e8397762` | a worker always starts with its standard streams (libosmocore 1.12.1 makes fd 2 close-on-exec) |
| `3c6f69207` | IPC link: detects a re-sent remainder with either osmo_io behaviour |
| `eb02eec6a` | tests: 1.12.1 log-file modes, sigtran 2.2.1 (no `listen` in ASP role), sock_diag instead of ss(8) |
| `4afb65028` | test: 'osmo-bsc' inside any path is not a program name |
| `323b9d995` | `contrib/aworker/l4-sigtran-e2e.sh`: L4 with the real programs over SCTP |
| `407534fcf` | test: empty configuration from /dev/null (zero-length fmemopen fails under ASan) |

`b990638b4` alone still has the pidfd build error it inherits from its base; `f8d309745` and every later commit
build (L1).

## 1. What was incompatible with the baseline

| Item | Baseline fact | Resolution |
|---|---|---|
| minimum versions (libosmocore >= 1.14.2, abis >= 2.2.0, netif >= 1.8.0, sigtran >= 2.3.0, mgcp-client >= 1.16.0) | raised by upstream's 1.15.0 release commit, not by A-worker | gone with the 1.14.0 base (>= 1.12.0 / 2.1.0 / 1.7.0 / 2.2.0 / 1.15.0); A-worker itself needs no newer API: it builds and links against 1.12.1 |
| `SYS_pidfd_open`, `SYS_pidfd_send_signal` | not named by glibc 2.27 / headers 4.15: compile error | numbers 434 / 424 (same on every architecture) |
| fencing needs a pidfd | Ubuntu 18.04's 4.15 kernel has none; Intel kernel unknown | pid + start time identity when there is no pidfd (`f8d309745`) |
| `close_range()` | glibc >= 2.34, Linux >= 5.9 | number 436 + `/proc/self/fd`; test helper |
| `log_target_file_set_nonblock()` (test) | libosmocore >= 1.13 | tests 1.12.1's two modes as its VTY selects them |
| `listen` in an ASP-role program (tests) | libosmo-sigtran >= 2.3.0 (ca40fb4) | the BSC is an M3UA client; tests count the ASP's client socket |
| osmo_io short send (test L14/L15) | 1.12.1 re-queues silently / reports 0 as completion | link closes `tx-partial` with either version (`3c6f69207`) |
| **stderr of exec'ed workers** | 1.12.1 `osmo_fd_register()` sets `FD_CLOEXEC` on fd 2 for `log stderr` | **production defect on the baseline**: workers lost their log and fd 2 was reused (a timerfd/socket); fixed in `9e8397762` |

## 2. Results (exact environment: image `gsm-infra/be-bionic-amd64:06d3346c4397`, Ubuntu 18.04.5, GCC 7.5.0,
glibc 2.27-3ubuntu1.6, baseline libraries of `components.tsv`; host kernel 7.0.0-44-generic)

| Level | Result | Evidence |
|---|---|---|
| L1 build + link | PASS | `_targets/lab-amd64/overlays/osmo-bsc=_work-osmo-bsc-aworker-407534fcf/evidence/20261214T174808-build` |
| L2 static | ELF/ABI PASS, highest `GLIBC_2.27` (= cap; `memfd_create`); kernel: no verdict (Intel kernel unknown); references `SYS_pidfd_*`, `SYS_close_range` (each with a fallback) | `.../20261214T175131-check` |
| L3 unit tests, uid 1000 | 27/27 PASS (9 upstream + 18 A-worker) | `.../20261214T174808-build` |
| L3 ASan + UBSan (`--enable-sanitize`) | 27/27 PASS, 0 sanitizer reports (LeakSanitizer on) | run with ASLR off, see 3. |
| L4 `l4-sigtran-e2e.sh` (osmo-stp 2.2.1 + bsc-aworker + osmo-bsc, M3UA over SCTP) | 28/28 PASS with pidfd; 28/28 PASS with `--no-pidfd` | start-up, ownership of the association, worker SIGKILL + restart, BSC SIGKILL + re-attach, SIGSTOP + fence + re-attach, shutdown and cleanup |

All of L3/L4 ran in the container on the **host** kernel 7.0 (pidfd available there; `--no-pidfd` forces the
fallback path). None of it is evidence for the Intel node's kernel.

## 3. Environment findings (not code results)

* GCC 7.5's ASan runtime hangs at start-up on this host kernel: an empty program hung in 11 of 30 runs, 0 of 30 with
  ASLR off. The sanitizer run therefore used `setarch -R` and `--security-opt seccomp=unconfined` (only to permit
  `personality(ADDR_NO_RANDOMIZE)`). This is a property of the build host, not of the laboratory.
* The build host's SCTP module was loaded (by creating an SCTP socket) during this work; the laboratory machines were
  not touched.

## 4. Open

* **Intel node kernel and libraries: unknown.** Run `probes/bsc-node.sh` on the node (read-only) and record the output
  as `board-measured` facts. It decides whether fencing uses pidfds (>= 5.3) or the pid + start time identity, and
  whether `close_range` is used or `/proc/self/fd`.
* The user osmo-bsc runs as on the node: tests ran as uid 1000; running as root is not validated.
* L4 covers the SIGTRAN level; BSSMAP to a real MSC (osmo-msc 1.15.0 + osmo-hlr) and the gsm-lab E2E are not run.
* 1.12.1 `log stderr`/`log file` make the descriptor non-blocking for every process sharing it (a file status flag):
  a worker writing to a full pipe/socket stderr could lose lines. Regular files are not affected.
* No runtime evidence on laboratory hardware.
