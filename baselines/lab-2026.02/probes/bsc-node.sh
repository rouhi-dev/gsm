#!/bin/bash
# Read-only probe of the Intel/AMD64 BSC node (osmo-bsc + A-worker). Run it ON that node, as the user that runs
# osmo-bsc (no root needed), and keep its output as evidence:
#     bash bsc-node.sh > bsc-node-$(hostname)-$(date +%Y%m%d).txt
# It changes nothing: no file is written, nothing is installed, started or stopped. The system-call checks call
# each call once, in this shell's python3, in a way that has no effect (see below), and print what the kernel answers.
# Output: "key<TAB>value" lines for baselines/<id>/facts.tsv (status board-measured, with the file as evidence).
set -u
kv() { printf '%s\t%s\n' "$1" "$2"; }
kv probe.date "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
kv probe.host "$(uname -n)"
kv bsc.kernel "$(uname -r) | $(uname -v)"
kv bsc.arch "$(uname -m)"
kv bsc.os "$(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown}")"
kv bsc.glibc "$(getconf GNU_LIBC_VERSION 2>/dev/null || echo unknown)"
kv bsc.libstdcxx "$(ls /usr/lib/x86_64-linux-gnu/libstdc++.so.6.* 2>/dev/null | sed 's#.*/##' | tr '\n' ' ')"
kv bsc.gcc "$(gcc --version 2>/dev/null | head -1 || echo none)"
kv bsc.kernel.preempt "$(uname -v | grep -oE 'PREEMPT[_A-Z]*' | head -1)"
kv bsc.cpus "$(nproc) online; isolcpus=$(grep -oE 'isolcpus=[^ ]*' /proc/cmdline || echo none)"
kv bsc.sctp "module $(grep -qw '^sctp' /proc/modules && echo loaded || echo not-loaded); protocol $(grep -q '^SCTP' /proc/net/protocols && echo registered || echo not-registered)"
kv bsc.rlimit_nofile "$(ulimit -Sn)/$(ulimit -Hn)"
kv bsc.pid_max "$(cat /proc/sys/kernel/pid_max 2>/dev/null)"
kv bsc.yama_ptrace_scope "$(cat /proc/sys/kernel/yama/ptrace_scope 2>/dev/null || echo n/a)"
kv bsc.user "$(id -un) uid $(id -u)"
# Kernel capabilities the A-worker uses or falls back from (each call is harmless):
#   pidfd_open(own pid) -> an fd that is closed again; close_range(~0U, ~0U, 0) closes nothing;
#   memfd_create("probe", MFD_CLOEXEC) -> an fd closed again; io_uring_setup(0, NULL) -> EINVAL if present.
if command -v python3 >/dev/null; then
	python3 - <<'PY'
import ctypes, errno, os
libc = ctypes.CDLL(None, use_errno=True)
libc.syscall.restype = ctypes.c_long
def probe(name, nr, *args):
    r = libc.syscall(ctypes.c_long(nr), *args)
    e = ctypes.get_errno()
    if r >= 0:
        if name in ("pidfd_open", "memfd_create"):
            os.close(r)
        res = "available"
    else:
        res = {errno.ENOSYS: "absent (ENOSYS)", errno.EPERM: "blocked (EPERM: seccomp?)",
               errno.EINVAL: "available (EINVAL for the probe arguments)",
               errno.EBADF: "available (EBADF for the probe arguments)"}.get(e, "error %s" % errno.errorcode.get(e, e))
    print("bsc.syscall.%s\t%s" % (name, res))
probe("pidfd_open", 434, ctypes.c_int(os.getpid()), ctypes.c_uint(0))
probe("pidfd_send_signal", 424, ctypes.c_int(-1), ctypes.c_int(0), ctypes.c_void_p(0), ctypes.c_uint(0))
probe("close_range", 436, ctypes.c_uint(0xffffffff), ctypes.c_uint(0xffffffff), ctypes.c_uint(0))
probe("memfd_create", 319, ctypes.c_char_p(b"probe"), ctypes.c_uint(1))
probe("io_uring_setup", 425, ctypes.c_uint(0), ctypes.c_void_p(0))
PY
else
	kv bsc.syscall "python3 not found: system calls not probed"
fi
# Installed Osmocom libraries and programs (prefix /usr/local as the laboratory installer uses, then /usr)
for pc in libosmocore libosmo-netif libosmoabis libosmo-sigtran libosmo-mgcp-client liburing; do
	v=$(PKG_CONFIG_PATH=/usr/local/lib/pkgconfig:/usr/lib/pkgconfig pkg-config --modversion "$pc" 2>/dev/null)
	kv "bsc.installed.$pc" "${v:-not found by pkg-config}"
done
for b in osmo-bsc bsc-aworker osmo-stp osmo-msc osmo-mgw; do
	p=$(command -v "$b" || ls /usr/local/bin/"$b" 2>/dev/null)
	kv "bsc.installed.$b" "${p:-not found}${p:+ ($("$p" --version 2>/dev/null | head -1))}"
done
kv bsc.packages "$(dpkg-query -W -f '${Package}=${Version} ' libc6 libtalloc2 libsctp1 libgnutls30 libpcsclite1 libusb-1.0-0 libmnl0 libortp13 libsqlite3-0 2>/dev/null)"
kv bsc.running "$(ps -eo user,pid,args 2>/dev/null | grep -E '[o]smo-|[b]sc-aworker' | awk '{print $1, $3}' | sort | uniq -c | tr -s ' ' | tr '\n' ';')"
