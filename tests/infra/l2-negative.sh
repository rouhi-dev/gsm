#!/bin/bash
# Self-test of the static checker (L2): it must FAIL on planted defects. Uses the ARM64 cross image.
#   tests/infra/l2-negative.sh        exit 0 = every planted defect was detected
# Planted: an x86-64 host binary (wrong machine/interpreter, too-new GLIBC, NEEDED outside the target) and a source
# line using pidfd_open/close_range (newer than the target kernel 4.19).
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$ROOT/environments/base.conf"
IMG=$(cd "$ROOT" && ./gsm image list | awk '$1=="be-bionic-cross-arm64" && $3=="present"{print $2}')
[[ -n "$IMG" ]] || { echo "build the image first: ./gsm image build be-bionic-cross-arm64"; exit 2; }
N="$ROOT/_cache/selftest-l2"; rm -rf "$N"; mkdir -p "$N/stage/fake/usr/local/bin" "$N/src/fake"
cp /bin/ls "$N/stage/fake/usr/local/bin/"
printf 'int f(int p){ return syscall(SYS_pidfd_open, p, 0) + close_range(3, 9, 0); }\n' > "$N/src/fake/t.c"
out=$(docker run --rm --network none -v "$ROOT:$ROOT:ro" -v "$N:$N" -e PTGT="$N" -e PROFILE=selftest -e RUN_ID=neg \
	-e ENV_TAG="$IMG" -e TARGET_CONF="$ROOT/targets/arm64-lx2160a.conf" -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
	"$IMG" bash "$ROOT/lib/gsm/check.sh" fake 2>&1)
rm -rf "$N"
f=0
for want in "elf-abi       FAIL" "machine 'Advanced Micro Devices X86-64'" "interpreter /lib64/ld-linux-x86-64.so.2" \
            "> cap 2.27" "not in stage or target system" "kernel-static FINDING" "pidfd_open (Linux >= 5.3)" "close_range (Linux >= 5.9)"; do
	grep -qF -- "$want" <<<"$out" && echo "[ OK ] detected: $want" || { echo "[FAIL] NOT detected: $want"; f=1; }
done
exit $f
