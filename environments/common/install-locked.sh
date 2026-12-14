#!/bin/bash
# Image-build step (runs as root inside `docker build`): install EXACTLY the locked packages, build the ARM64 target
# sysroot from the locked .debs, and record a verification report in /etc/gsm-infra/verify.txt. Any mismatch fails the build.
#   install-locked.sh <snapshot-url> <ports-url>
set -euo pipefail
SNAP=$1 PORTS=$2
D=/etc/gsm-infra
export DEBIAN_FRONTEND=noninteractive
A="-o Acquire::https::Verify-Peer=false"            # only for the TLS bootstrap; Release files are GPG-verified by apt
lock() { grep -v '^#' "$1" | awk 'NF>=2'; }
report() { echo "$*" >> $D/verify.txt; }
: > $D/verify.txt

dpkg-query -W -f '${Package} ${Version}\n' | sort > $D/base.dpkg          # what the base archive itself contains
cross=0; [[ -f $D/sysroot.lock ]] && cross=1
{
	for s in bionic bionic-updates bionic-security; do
		echo "deb [arch=amd64] $SNAP $s main restricted universe multiverse"
		(( cross )) && echo "deb [arch=arm64] $PORTS $s main restricted universe multiverse"
	done
} > /etc/apt/sources.list
(( cross )) && dpkg --add-architecture arm64

# 1. TLS bootstrap: ca-certificates (and its dependencies) at their locked versions
apt-get $A update -qq
boot=$(lock $D/packages.lock | awk '$1 ~ /^(ca-certificates|openssl|libssl1.1)$/ {print $1"="$2}')
# shellcheck disable=SC2086
apt-get $A install -y -qq --no-install-recommends $boot >/dev/null
rm -rf /var/lib/apt/lists/*; apt-get update -qq

# 2. every locked host package, exact version
# shellcheck disable=SC2046
apt-get install -y -qq --no-install-recommends $(lock $D/packages.lock | awk '{print $1"="$2}') > $D/apt-install.log 2>&1 ||
	{ tail -n 20 $D/apt-install.log; exit 1; }
dpkg-query -W -f '${Package} ${Version}\n' | sort > $D/installed.dpkg
ok=1
while read -r n v a s; do
	got=$(awk -v n="$n" '$1==n{print $2}' $D/installed.dpkg)
	[[ "$got" == "$v" ]] || { report "MISMATCH $n: locked $v, installed ${got:-none}"; ok=0; }
done < <(lock $D/packages.lock)
extra=$(join -v1 <(cut -d' ' -f1 $D/installed.dpkg) <(cat <(cut -d' ' -f1 $D/base.dpkg) <(lock $D/packages.lock | cut -d' ' -f1) | sort -u))
[[ -z "$extra" ]] || { report "UNLOCKED packages installed: $(echo $extra)"; ok=0; }
report "host packages: $(lock $D/packages.lock | wc -l) locked, $(wc -l < $D/installed.dpkg) installed (base archive: $(wc -l < $D/base.dpkg))"

# 3. ARM64 target sysroot: locked .debs, SHA256-checked, extracted (never installed into the image)
if (( cross )); then
	mkdir -p /opt/sysroot /tmp/debs; cd /tmp/debs
	while read -r n v a s; do
		q=$n; [[ $a == arm64 ]] && q="$n:arm64"
		apt-get download -qq "$q=$v" >/dev/null 2>&1 || { report "DOWNLOAD FAILED $q=$v"; ok=0; continue; }
		f=$(ls -1 "${n}_"*"_${a}.deb" 2>/dev/null | head -1)
		got=$(sha256sum "$f" | cut -d' ' -f1)
		[[ "$got" == "$s" ]] || { report "SHA256 MISMATCH $f: $got != $s"; ok=0; continue; }
		dpkg-deb -x "$f" /opt/sysroot
		echo "$n $v $a $got" >> $D/sysroot.manifest
	done < <(lock $D/sysroot.lock)
	# absolute symlinks (e.g. libfoo.so -> /lib/aarch64-linux-gnu/libfoo.so.1) must resolve inside the sysroot
	find /opt/sysroot -type l | while read -r l; do
		t=$(readlink "$l"); [[ $t == /* ]] || continue
		ln -sfn "$(realpath -m --relative-to="$(dirname "$l")" "/opt/sysroot$t")" "$l"
	done
	n_abs=$(find /opt/sysroot -type l -lname '/*' | wc -l)
	[[ $n_abs == 0 ]] || { report "absolute symlinks left in sysroot: $n_abs"; ok=0; }
	report "ARM64 sysroot: $(lock $D/sysroot.lock | wc -l) locked .debs, $(wc -l < $D/sysroot.manifest 2>/dev/null || echo 0) extracted with matching SHA256 -> /opt/sysroot"
	rm -rf /tmp/debs
fi
rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*.deb
if (( ok )); then report "RESULT OK"; else report "RESULT FAIL"; cat $D/verify.txt; exit 1; fi
