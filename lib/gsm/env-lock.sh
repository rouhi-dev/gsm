#!/bin/bash
# Resolve the exact package closure of a build environment (runs INSIDE the imported base image, as root, with network).
#   env-lock.sh <env-dir> <snapshot-url> <ports-url>
# Writes to stdout:  "pkg <name> <version> <arch> <sha256>"  for packages.txt    (installed into the image)
#                    "sys <name> <version> <arch> <sha256>"  for sysroot.txt     (extracted into the ARM64 target sysroot)
# Nothing is installed: resolution uses `apt-get install -s` (simulation) only.
set -euo pipefail
ENVDIR=$1 SNAP=$2 PORTS=$3
export DEBIAN_FRONTEND=noninteractive
A="-o Acquire::https::Verify-Peer=false -o APT::Get::Assume-Yes=true"   # Release files are still GPG-verified by apt
names() { grep -v '^\s*#' "$1" | tr -s ' \n' ' '; }

{
	for s in bionic bionic-updates bionic-security; do
		echo "deb [arch=amd64] $SNAP $s main restricted universe multiverse"
		[[ -f "$ENVDIR/sysroot.txt" ]] && echo "deb [arch=arm64] $PORTS $s main restricted universe multiverse"
	done
} > /etc/apt/sources.list
[[ -f "$ENVDIR/sysroot.txt" ]] && dpkg --add-architecture arm64
apt-get $A update -qq >/dev/null

# closure of a package list as "name version arch", from the simulated installation
# "Inst <name> [<old version>] (<new version> <suite> [<arch>]) [...]": version from the "(" token, arch from "[<arch>])"
closure() { apt-get $A install -s --no-install-recommends "$@" | awk '/^Inst /{v=""; a=""; for (i=3;i<=NF;i++) { if (v=="" && $i ~ /^\(/) v=substr($i,2); if ($i ~ /^\[[a-z0-9]+\]\)$/) a=substr($i,2,length($i)-3) } print $2, v, a}'; }
sha() { apt-cache show "$1=$2" 2>/dev/null | awk '/^SHA256: /{print $2; exit}'; }

# shellcheck disable=SC2046
closure $(names "$ENVDIR/packages.txt") | while read -r n v a; do
	echo "pkg ${n%%:*} $v $a $(sha "$n" "$v")"
done
if [[ -f "$ENVDIR/sysroot.txt" ]]; then
	# provided by the cross toolchain (libc6-dev-arm64-cross, libstdc++-7-dev-arm64-cross, ...) -> never from the sysroot
	skip='^(libc6|libc6-dev|libc-dev-bin|linux-libc-dev|libgcc1|libgcc-[0-9]+-dev|libstdc\+\+6|libstdc\+\+-[0-9]+-dev|gcc-[0-9]+-base|libc-bin|libcrypt1|libcrypt-dev)$'
	# shellcheck disable=SC2046
	# entries marked "<name>!nodeps" are taken alone (e.g. dahdi-source: only its header is needed, not its build tools)
	{ closure $(names "$ENVDIR/sysroot.txt" | tr ' ' '\n' | grep -v '!nodeps$' | sed 's/$/:arm64/' | tr '\n' ' ')
	  for x in $(names "$ENVDIR/sysroot.txt" | tr ' ' '\n' | grep '!nodeps$' | sed 's/!nodeps$//'); do
		apt-cache policy "$x" | awk -v n="$x" '/Candidate:/{print n, $2, "all"}'; done; } |
	while read -r n v a; do
		b=${n%%:*}
		[[ "$a" == arm64 || "$a" == all ]] || continue
		[[ "$b" =~ $skip ]] && continue
		q=$b; [[ "$a" == arm64 ]] && q="$b:arm64"
		echo "sys $b $v $a $(sha "$q" "$v")"
	done
fi
