#!/bin/bash
# Static checks (level L2) of a profile's staged binaries (runs INSIDE the profile's build image, network off).
#   check.sh [component...]          (default: every staged component)
# ELF/ABI: architecture, interpreter, NEEDED closure inside stage + target system, RPATH/RUNPATH hygiene,
#          highest GLIBC_ / GLIBCXX_ symbol versions against the target caps.
# Kernel:  references (in the component's source and in the ELF imports) to system calls / features newer than the
#          target kernel, from targets/kernel/*.caps. STATIC ONLY: a finding means "references a capability the target
#          kernel lacks"; whether a working fallback exists needs review and runtime evidence (L5).
set -uo pipefail
shopt -s nullglob
# shellcheck disable=SC1090
source "$TARGET_CONF"
WORK="${WORK:-$PTGT}"   # an overlay's area: its own stage/src are checked; the baseline stages complete the NEEDED closure
EV="$WORK/evidence/$RUN_ID"; mkdir -p "$EV"; RES="$EV/results.tsv"; : >> "$RES"
trap 'chown -R "$HOST_UID:$HOST_GID" "$PTGT" 2>/dev/null' EXIT
rec() { printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" >> "$RES"; printf '%-16s %-3s %-13s %-8s %s\n' "$1" "$2" "$3" "$4" "$5"; }
vmax() { sort -V | tail -1; }
vle() { [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" == "$1" ]]; }
{ echo "profile      $PROFILE"; echo "run          $RUN_ID"; echo "image        $ENV_TAG"; echo "target       $TARGET_NAME"; } > "$EV/manifest.txt"

comps=("$@"); (( ${#comps[@]} )) || for d in "$WORK"/stage/*/; do comps+=("$(basename "$d")"); done
if [[ $TARGET_ARCH == aarch64 ]]; then
	SYS="/opt/sysroot/lib/$TARGET_TRIPLET /opt/sysroot/usr/lib/$TARGET_TRIPLET /usr/$TARGET_TRIPLET/lib /opt/sysroot/usr/lib"
else
	SYS="/lib/$TARGET_TRIPLET /usr/lib/$TARGET_TRIPLET /lib64 /usr/lib"
fi
STAGELIBS=$(for d in "$WORK"/stage/*/ $([[ "$WORK" != "$PTGT" ]] && echo "$PTGT"/stage/*/); do for l in usr/local/lib usr/lib lib; do [[ -d "$d$l" ]] && printf '%s ' "$d$l"; done; done)
CAPS="$(dirname "$TARGET_CONF")/${TARGET_KERNEL_CAPS:-none}"

printf '%-16s %-3s %-13s %-8s %s\n' COMPONENT LVL CHECK STATUS DETAIL
for c in "${comps[@]}"; do
	st="$WORK/stage/$c" srcd="$WORK/src/$c"
	[[ -d "$st" ]] || { st="$PTGT/stage/$c" srcd="$PTGT/src/$c"; }
	[[ -d "$st" ]] || { rec "$c" L2 elf-abi FAIL "not staged (build it first)"; continue; }
	n=0 bad=() glibc="" glibcxx=""
	while read -r f; do
		head -c4 "$f" 2>/dev/null | grep -q $'\x7fELF' || continue
		n=$((n+1)); rel=${f#"$st"/}
		m=$(readelf -h "$f" 2>/dev/null | awk -F: '/Machine:/{gsub(/^ +/,"",$2); print $2}')
		[[ "$m" == "$TARGET_ELF_MACHINE" ]] || bad+=("$rel: machine '$m'")
		it=$(readelf -l "$f" 2>/dev/null | sed -n 's/.*Requesting program interpreter: \(.*\)]/\1/p')
		[[ -z "$it" || "$it" == "$TARGET_INTERP" ]] || bad+=("$rel: interpreter $it")
		rp=$(readelf -d "$f" 2>/dev/null | sed -n 's/.*(R\(UN\)\{0,1\}PATH).*\[\(.*\)\]/\2/p')
		[[ -z "$rp" || ! "$rp" =~ (/home/|/tmp/|_targets|_build) ]] || bad+=("$rel: build path in RPATH/RUNPATH $rp")
		for need in $(readelf -d "$f" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'); do
			found=0; for d in $STAGELIBS $SYS; do [[ -e "$d/$need" ]] && { found=1; break; }; done
			(( found )) || bad+=("$rel: NEEDED $need not in stage or target system")
		done
		g=$(readelf -V "$f" 2>/dev/null | grep -oE 'GLIBC_[0-9]+(\.[0-9]+)+' | sed 's/GLIBC_//' | vmax); [[ -n "$g" ]] && glibc=$(printf '%s\n%s\n' "$glibc" "$g" | vmax)
		x=$(readelf -V "$f" 2>/dev/null | grep -oE 'GLIBCXX_[0-9]+(\.[0-9]+)+' | sed 's/GLIBCXX_//' | vmax); [[ -n "$x" ]] && glibcxx=$(printf '%s\n%s\n' "$glibcxx" "$x" | vmax)
	done < <(find "$st" -type f)
	[[ -n "$glibc" ]] && ! vle "$glibc" "$TARGET_GLIBC_MAX" && bad+=("needs GLIBC_$glibc > cap $TARGET_GLIBC_MAX")
	[[ -n "$glibcxx" ]] && ! vle "$glibcxx" "$TARGET_GLIBCXX_MAX" && bad+=("needs GLIBCXX_$glibcxx > cap $TARGET_GLIBCXX_MAX")
	detail="$n ELF (target $TARGET_ELF_MACHINE), highest GLIBC_${glibc:-none}${glibcxx:+, GLIBCXX_$glibcxx} (caps $TARGET_GLIBC_MAX/$TARGET_GLIBCXX_MAX)"
	if (( ${#bad[@]} )); then rec "$c" L2 elf-abi FAIL "$detail; ${bad[*]:0:5}"; else rec "$c" L2 elf-abi PASS "$detail; NEEDED closure complete; no build paths"; fi

	# kernel capabilities (static)
	if [[ ! -f "$CAPS" ]]; then
		hits=$(grep -rhoE '\b(SYS|__NR)_(pidfd_[a-z_]+|close_range|io_uring_[a-z]+|clone3|openat2)\b' "$srcd" 2>/dev/null | sort -u | tr '\n' ' ')
		rec "$c" L2 kernel-static INFO "target kernel unknown (facts.tsv): no verdict${hits:+; references: $hits}"
		continue
	fi
	finds=()
	while IFS=$'\t' read -r kind name ver note; do
		[[ "$kind" =~ ^(syscall|feature)$ ]] || continue
		vle "$ver" "$TARGET_KERNEL" && continue                       # available on the target kernel
		pat="\\b$name\\b"; [[ $kind == syscall ]] && pat="\\b(SYS_|__NR_)$name\\b|\\b$name[[:space:]]*\\("
		loc=$(grep -rnE "$pat" "$srcd" --include='*.[ch]' --include='*.cpp' --include='*.cc' 2>/dev/null | head -3 | sed "s#${srcd%/*}/##" | cut -d: -f1,2 | tr '\n' ' ')
		imp=$(for f in $(find "$st" -type f); do readelf --dyn-syms -W "$f" 2>/dev/null | awk -v s="$name" '$7=="UND" && $8 ~ "^"s"(@|$)"{print "ELF-import"; exit}'; done | head -1)
		[[ -n "$loc$imp" ]] && finds+=("$name (Linux >= $ver) ${imp:+$imp }${loc}")
	done < "$CAPS"
	if (( ${#finds[@]} )); then
		rec "$c" L2 kernel-static FINDING "references capabilities absent in target kernel $TARGET_KERNEL: ${finds[*]}; fallback/runtime behaviour NOT verified (needs review + L5)"
	else
		rec "$c" L2 kernel-static PASS "no reference to capabilities newer than $TARGET_KERNEL (static)"
	fi
done
