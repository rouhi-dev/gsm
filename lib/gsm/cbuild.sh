#!/bin/bash
# Profile build runner (runs INSIDE the profile's build image, as root, network off, repository mounted read-only).
#   cbuild.sh <check:0|1> <jobs> <component...>
# Environment (set by ./gsm): ROOT PTGT PROFILE BASELINE_DIR PROFILE_MODE TARGET_CONF RUN_ID ENV_TAG HOST_UID HOST_GID
#
# For every component, in the given (dependency) order:
#   fresh copy of the verified source export (_targets/<p>/src/<c>, written by baseline.py) -> _targets/<p>/build/<c>
#   autoreconf + configure with the laboratory prefix/flags (baseline build.conf) + make [+ make check] + make install
#   (make check runs as the invoking user's uid/gid, not as root: tests of permissions and uids mean what they say)
#   into its own stage _targets/<p>/stage/<c>, then replayed into the container's target root so dependents use it.
# Results: _targets/<p>/evidence/<run>/results.tsv  (component, level, check, status, detail) + logs/<run>/<c>.log
set -uo pipefail
shopt -s nullglob
DO_CHECK=$1 JOBS=$2; shift 2
COMPS=("$@")
# shellcheck disable=SC1090
source "$BASELINE_DIR/build.conf"; source "$TARGET_CONF"
WORK="${WORK:-$PTGT}"            # = PTGT for baseline runs; PTGT/overlays/<id> for overlay runs
EV="$WORK/evidence/$RUN_ID"; LOGD="$WORK/logs/$RUN_ID"
mkdir -p "$EV" "$LOGD" "$WORK/stage" "$WORK/build"
RES="$EV/results.tsv"; : >> "$RES"
trap 'chown -R "$HOST_UID:$HOST_GID" "$PTGT" 2>/dev/null' EXIT
rec() { printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" >> "$RES"; }
say() { printf '%-16s %-3s %-12s %-8s %s\n' "$1" "$2" "$3" "$4" "$5"; rec "$@"; }

# ---- environment facts for the manifest (what this run actually used)
{
	echo "profile      $PROFILE"
	echo "run          $RUN_ID"
	echo "image        $ENV_TAG"
	echo "baseline     $(basename "$BASELINE_DIR")"
	echo "target       $TARGET_NAME ($TARGET_ARCH; glibc cap $TARGET_GLIBC_MAX; kernel $TARGET_KERNEL)"
	echo "mode         $PROFILE_MODE"
	echo "os           $(. /etc/os-release; echo "$PRETTY_NAME")"
	echo "host kernel  $(uname -r)   (the container shares the HOST kernel: NOT the laboratory kernel)"
	echo "lock sha256  $(sha256sum /etc/gsm-infra/packages.lock | cut -c1-16)$([[ -f /etc/gsm-infra/sysroot.lock ]] && echo " sysroot $(sha256sum /etc/gsm-infra/sysroot.lock | cut -c1-16)")"
	echo "image check  $(tail -1 /etc/gsm-infra/verify.txt)"
} > "$EV/manifest.txt"

# ---- toolchain and target root
if [[ "$PROFILE_MODE" == cross ]]; then
	T=$TARGET_TRIPLET SR=/opt/target-root
	rm -rf "$SR"; cp -a /opt/sysroot "$SR"
	export CC="$T-gcc-7" CXX="$T-g++-7" CPP="$T-cpp-7" AR="$T-ar" RANLIB="$T-ranlib" STRIP="$T-strip" NM="$T-nm" LD="$T-ld"
	export PKG_CONFIG_SYSROOT_DIR="$SR"
	export PKG_CONFIG_LIBDIR="$SR/usr/local/lib/pkgconfig:$SR/usr/lib/pkgconfig:$SR/usr/lib/$T/pkgconfig:$SR/usr/share/pkgconfig"
	LIBDIRS="$SR/usr/local/lib $SR/usr/lib $SR/usr/lib/$T $SR/lib/$T"
	export CPPFLAGS="-I$SR/usr/local/include -I$SR/usr/include -I$SR/usr/include/$T"
	export LDFLAGS="$(for d in $LIBDIRS; do printf -- '-L%s -Wl,-rpath-link,%s ' "$d" "$d"; done)"
	CONF_HOST=(--host="$T" --build=x86_64-pc-linux-gnu)
	echo "toolchain    $($CC --version | head -1); glibc $(dpkg-query -W -f '${Version}' libc6-dev-arm64-cross); headers $(dpkg-query -W -f '${Version}' linux-libc-dev-arm64-cross); sysroot $(wc -l < /etc/gsm-infra/sysroot.manifest) debs" >> "$EV/manifest.txt"
else
	SR=/; CONF_HOST=()
	echo "toolchain    $(gcc --version | head -1); glibc $(dpkg-query -W -f '${Version}' libc6-dev); headers $(dpkg-query -W -f '${Version}' linux-libc-dev)" >> "$EV/manifest.txt"
fi
replay() { cp -a "$1/." "$SR/"; [[ "$PROFILE_MODE" == native ]] && ldconfig; }

# ---- components already staged (baseline stages of the profile; for overlay runs also the overlay's own) and not
#      rebuilt now are replayed first, with their recorded provenance
for st in "$PTGT"/stage/*/ $([[ "$WORK" != "$PTGT" ]] && echo "$WORK"/stage/*/); do
	c=$(basename "$st"); [[ " ${COMPS[*]} " == *" $c "* ]] && continue
	replay "$st"; echo "replayed     $c from ${st#$ROOT/} ($(cat "${st%/}.stamp" 2>/dev/null || echo 'no stamp'))" >> "$EV/manifest.txt"
done

printf '%-16s %-3s %-12s %-8s %s\n' COMPONENT LVL CHECK STATUS DETAIL
for c in "${COMPS[@]}"; do
	if [[ -n "${BLOCKED[$c]:-}" ]]; then say "$c" L1 build BLOCKED "${BLOCKED[$c]}"; continue; fi
	src="$WORK/src/$c"
	[[ -d "$src" ]] || { say "$c" L1 build FAIL "source not exported"; continue; }
	b="$WORK/build/$c" st="$WORK/stage/$c" log="$LOGD/$c.log"
	rm -rf "$b" "$st"; mkdir -p "$b" "$st"; cp -a "$src" "$b/src"; chmod -R u+w "$b/src"
	[[ -n "${EXCLUDED[$c]:-}" ]] && say "$c" L1 scope EXCLUDED "${EXCLUDED[$c]}"
	failed=""
	step() { local name=$1; shift; echo "### $name: $*" >> "$log"; "$@" >> "$log" 2>&1 || { failed="$name"; return 1; }; }
	sps="${SUBPROJECTS[$c]:-.}"; first_sp="${sps%% *}"
	for sp in $sps; do
		s="$b/src/$sp"; o="$b/obj/$sp"
		if [[ -f "$s/configure.ac" ]]; then
			mkdir -p "$o"
			step autoreconf bash -c "cd '$s' && autoreconf -fi" &&
			step configure bash -c "cd '$o' && '$s/configure' --prefix='${PREFIX[$c]}' ${CONF_HOST[*]} ${CONFIGURE[$c]}" || break
		elif [[ -x "$s/configure" ]]; then                      # liburing: hand-written configure, in-tree build
			o="$s"; cross=(); [[ "$PROFILE_MODE" == cross ]] && cross=(--cc="$CC" --cxx="$CXX")
			step configure bash -c "cd '$s' && ./configure --prefix='${PREFIX[$c]}' ${cross[*]} ${CONFIGURE[$c]}" || break
		else failed="no configure script in $sp"; break; fi
		step make make -C "$o" -j"$JOBS" || break
		if (( DO_CHECK )); then
			if [[ "${CHECK[$c]:-make-check}" != make-check ]]; then
				[[ "$sp" == "${first_sp}" || "$sp" == . ]] && say "$c" L3 unit-tests SKIPPED "${CHECK[$c]#none: }"
			elif [[ "$PROFILE_MODE" == cross ]]; then
				[[ "$sp" == "${first_sp}" || "$sp" == . ]] && say "$c" L3 unit-tests SKIPPED "ARM64 binaries are not executable on the AMD64 build host (no approved emulation)"
			elif chown -R "$HOST_UID:$HOST_GID" "$b" &&
			     step check chroot --userspec="$HOST_UID:$HOST_GID" / env HOME=/tmp make -C "$o" -j"$JOBS" check; then
				say "$c" L3 unit-tests PASS "$sp: $(grep -hE 'tests? (was|were) successful|^# PASS|tests? were skipped' "$log" | tail -2 | tr '\n' ' ') [container, HOST kernel $(uname -r), uid $HOST_UID]"
			else
				say "$c" L3 unit-tests FAIL "$sp: $(grep -hE '^ *[0-9]+: .*FAILED|tests? failed|^# FAIL' "$log" | tail -4 | tr '\n' ' ')"
				failed=""; find "$o" -path '*testsuite.dir/*/testsuite.log' -exec cp --parents {} "$LOGD/" \; 2>/dev/null
				# known ENVIRONMENT causes are added as a diagnosis; the status stays FAIL (never hidden)
				if grep -rqs 'io_uring_queue_init(): Operation not permitted' "$o"/tests/testsuite.dir; then
					say "$c" L3 diagnosis INFO "io_uring test: io_uring_setup denied (EPERM) by the container's default seccomp policy; environment-caused, not a code result; the target kernel's behaviour is a separate question (facts.tsv)"
				fi
			fi
		fi
		step install make -C "$o" install DESTDIR="$st" || break
	done
	if [[ -n "$failed" ]]; then
		say "$c" L1 build FAIL "step '$failed' failed: $(grep -hE 'error:|Error [0-9]|No package|not found|requested .* but version' "$log" | head -3 | tr '\n' ' ' | cut -c1-300) (log: logs/$RUN_ID/$c.log)"
		continue
	fi
	# libtool archives carry absolute build-host paths; not needed by dependents (as in Debian packaging)
	[[ "$PROFILE_MODE" == cross ]] && find "$st" -name '*.la' -delete
	replay "$st"
	grep "^$c	" "$EV/sources.tsv" | cut -f2- | tr '\t' ' ' > "$WORK/stage/$c.stamp"
	pcs=$(find "$st" -name '*.pc' | while read -r p; do m=$(basename "$p" .pc); printf '%s=%s ' "$m" "$(pkg-config --modversion "$m" 2>/dev/null)"; done)
	say "$c" L1 build PASS "installed to ${PREFIX[$c]} ($(find "$st" -type f | wc -l) files)${pcs:+; pkg-config: $pcs}"
done
