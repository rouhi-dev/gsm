# Laboratory-baseline infrastructure for ./gsm (bash; sourced by ./gsm only for its own commands or with --profile).
# Design and rules: docs/INFRASTRUCTURE.md. Nothing here changes a submodule repository, a gitlink, components.conf,
# config/build.conf, _build/ or _install/: profile work happens in _targets/<profile>/ and _cache/ only, and the
# containers mount the repository read-only.

INFRA="$ROOT/lib/gsm"
TARGETS_DIR="$ROOT/_targets"
CACHE_DIR="$ROOT/_cache"
PY=(python3 -I -B)                          # never write bytecode into the repository

# ---------------------------------------------------------------- profiles
profile_load() { # name -> PROFILE_* , TARGET_* , baseline paths
	local p="$1" f="$ROOT/profiles/$1.conf"
	[[ -f "$f" ]] || die "unknown profile '$p' (./gsm profile list)"
	unset PROFILE_DESCRIPTION PROFILE_BASELINE PROFILE_TARGET PROFILE_ENV PROFILE_MODE PROFILE_NODE PROFILE_COMPONENTS \
		PROFILE_OPTIONAL PROFILE_TEST_ENV PROFILE_BLOCKED PROFILE_VARIANT PROFILE_WORKSPACE
	# shellcheck disable=SC1090
	source "$f"
	PROFILE="$p"
	[[ -n "${PROFILE_WORKSPACE:-}" ]] && return 0
	BASELINE_DIR="$ROOT/baselines/$PROFILE_BASELINE"
	[[ -d "$BASELINE_DIR" ]] || die "profile $p: baseline $PROFILE_BASELINE missing"
	# shellcheck disable=SC1090
	source "$ROOT/targets/$PROFILE_TARGET.conf"
	PTGT="$TARGETS_DIR/$p"
}

cmd_profile() {
	local sub="${1:-list}"; shift || true
	case "$sub" in
	list)
		printf '%-18s %-6s %-14s %-24s %s\n' PROFILE NODE TARGET ENVIRONMENT DESCRIPTION
		local f n
		for f in "$ROOT"/profiles/*.conf; do
			n="$(basename "$f" .conf)"; ( profile_load "$n"
			printf '%-18s %-6s %-14s %-24s %s\n' "$n" "${PROFILE_NODE:--}" "${PROFILE_TARGET:--}" "${PROFILE_ENV:--}" "$PROFILE_DESCRIPTION" )
		done;;
	show)
		local p="${1:-${OPT_PROFILE:-}}"; [[ -n "$p" ]] || die "usage: ./gsm profile show <profile>"
		profile_load "$p"
		head1 "Profile $p"
		echo "  $PROFILE_DESCRIPTION"
		if [[ -n "${PROFILE_WORKSPACE:-}" ]]; then echo "  = ./gsm build without --profile (evidence level L0, no laboratory claim)"; return 0; fi
		echo "  baseline $PROFILE_BASELINE | target $PROFILE_TARGET ($TARGET_ARCH, glibc cap $TARGET_GLIBC_MAX, kernel $TARGET_KERNEL)"
		echo "  environment $PROFILE_ENV ($PROFILE_MODE) | node $PROFILE_NODE | tests: $PROFILE_TEST_ENV"
		[[ -n "${PROFILE_BLOCKED:-}" ]] && warn "profile blocked: $PROFILE_BLOCKED"
		"${PY[@]}" "$INFRA/baseline.py" show --root "$ROOT" --baseline "$PROFILE_BASELINE" \
			--components "$PROFILE_COMPONENTS" --optional "${PROFILE_OPTIONAL:-}";;
	*) die "usage: ./gsm profile list|show <profile>";;
	esac
}

cmd_facts() { # [--baseline B] [--status S]
	local b=lab-2026.02 st=""
	while (( $# )); do case "$1" in --baseline) b="$2"; shift 2;; --status) st="$2"; shift 2;; *) die "facts: unknown option $1";; esac; done
	local f="$ROOT/baselines/$b/facts.tsv"; [[ -f "$f" ]] || die "no facts for baseline $b"
	awk -F'\t' -v s="$st" '!/^#/ && NF && (s=="" || $3==s) {printf "%-34s %-15s %s\n      evidence: %s (%s)\n", $1, $3, $2, $4, $5}' "$f"
}

# ---------------------------------------------------------------- sources (python helper does the git work)
cmd_sources() {
	local sub="${1:-verify}"; shift || true
	local p="${OPT_PROFILE:-lab-amd64}"; profile_load "$p"
	case "$sub" in
	verify|fetch) "${PY[@]}" "$INFRA/baseline.py" "$sub" --root "$ROOT" --baseline "$PROFILE_BASELINE" \
			--components "${*:-$PROFILE_COMPONENTS ${PROFILE_OPTIONAL:-}}" --cache "$CACHE_DIR";;
	deps) "${PY[@]}" "$INFRA/baseline.py" deps --root "$ROOT" --baseline "$PROFILE_BASELINE" \
			--components "$PROFILE_COMPONENTS" --cache "$CACHE_DIR";;
	*) die "usage: ./gsm [--profile P] sources verify|fetch|deps [component...]";;
	esac
}

# ---------------------------------------------------------------- build environments
env_conf() { # env -> ENV_DIR, ENV_TAG (content-addressed), base.conf variables
	# shellcheck disable=SC1091
	source "$ROOT/environments/base.conf"
	ENV_NAME="$1"; ENV_DIR="$ROOT/environments/$1"
	[[ -f "$ENV_DIR/Dockerfile" ]] || die "unknown build environment '$1'"
	local h; h="$( { echo "$BASE_SHA256 $SNAPSHOT $PORTS_URL"; cat "$ENV_DIR"/Dockerfile "$ENV_DIR"/*.lock "$ROOT/environments/common/install-locked.sh" 2>/dev/null; } | sha256sum | cut -c1-12)"
	ENV_TAG="gsm-infra/$1:$h"
}

env_base() { # import the provided archive once, after verifying its SHA256
	# shellcheck disable=SC1091
	source "$ROOT/environments/base.conf"
	if docker image inspect "$BASE_IMAGE" >/dev/null 2>&1; then
		[[ "$(docker image inspect -f '{{index .Config.Labels "org.gsm-infra.base-sha256"}}' "$BASE_IMAGE")" == "$BASE_SHA256" ]] ||
			{ fail "$BASE_IMAGE exists but is not labelled with the archive SHA256"; return 1; }
		ok "base image $BASE_IMAGE (archive SHA256 ${BASE_SHA256:0:12}…)"; return 0
	fi
	[[ -f "$BASE_ARCHIVE" ]] || { fail "base archive not found: $BASE_ARCHIVE (GSM_BASE_ARCHIVE overrides the path)"; return 1; }
	local s; s="$(sha256sum "$BASE_ARCHIVE" | cut -d' ' -f1)"
	[[ "$s" == "$BASE_SHA256" ]] || { fail "base archive SHA256 $s != $BASE_SHA256"; return 1; }
	docker import --change 'CMD ["/bin/bash"]' --change "LABEL org.gsm-infra.base-sha256=$BASE_SHA256" \
		--change "LABEL org.gsm-infra.base-archive=$(basename "$BASE_ARCHIVE")" "$BASE_ARCHIVE" "$BASE_IMAGE" >/dev/null ||
		{ fail "docker import failed"; return 1; }
	ok "imported $BASE_ARCHIVE (SHA256 verified) as $BASE_IMAGE"
}

cmd_image() {
	local sub="${1:-list}" e="${2:-}"
	case "$sub" in
	list) local d; for d in "$ROOT"/environments/*/; do [[ -f "$d/Dockerfile" ]] || continue; env_conf "$(basename "$d")"
		printf '%-24s %-48s %s\n' "$ENV_NAME" "$ENV_TAG" "$(docker image inspect "$ENV_TAG" >/dev/null 2>&1 && echo present || echo 'not built')"; done;;
	base) env_base;;
	lock) # resolve the exact closure into <env>/packages.lock (+ sysroot.lock); review the diff before committing
		[[ -n "$e" ]] || die "usage: ./gsm image lock <environment>"; env_conf "$e"; env_base || return 1
		local out; out="$(docker run --rm -v "$ENV_DIR:/env:ro" -v "$INFRA/env-lock.sh:/env-lock.sh:ro" "$BASE_IMAGE" \
			bash /env-lock.sh /env "$SNAPSHOT_URL" "$PORTS_URL")" || { fail "lock resolution failed"; return 1; }
		{ echo "# exact package closure of $e (generated by ./gsm image lock; status PROVISIONAL: no lab dpkg manifest yet)"
		  echo "# name version arch sha256"; awk '$1=="pkg"{print $2, $3, $4, $5}' <<<"$out" | sort; } > "$ENV_DIR/packages.lock"
		ok "$(grep -vc '^#' "$ENV_DIR/packages.lock") packages -> environments/$e/packages.lock"
		if grep -q '^sys ' <<<"$out"; then
			{ echo "# exact ARM64 target-sysroot closure of $e (ports.ubuntu.com; PROVISIONAL; NOT the board rootfs)"
			  echo "# name version arch sha256"; awk '$1=="sys"{print $2, $3, $4, $5}' <<<"$out" | sort; } > "$ENV_DIR/sysroot.lock"
			ok "$(grep -vc '^#' "$ENV_DIR/sysroot.lock") sysroot packages -> environments/$e/sysroot.lock"
		fi
		awk '!/^#/ && $4==""{print "  no SHA256 for "$1" "$2}' "$ENV_DIR"/*.lock | head;;
	build)
		[[ -n "$e" ]] || die "usage: ./gsm image build <environment>"; env_conf "$e"; env_base || return 1
		[[ -f "$ENV_DIR/packages.lock" ]] || { fail "no packages.lock (./gsm image lock $e)"; return 1; }
		if docker image inspect "$ENV_TAG" >/dev/null 2>&1; then ok "$ENV_TAG already built"; else
			mkdir -p "$CACHE_DIR/logs"
			echo "       building $ENV_TAG (log: _cache/logs/env-$e.log)"
			docker build --pull=false --build-arg BASE="$BASE_IMAGE" --build-arg SNAPSHOT_URL="$SNAPSHOT_URL" \
				--build-arg PORTS_URL="$PORTS_URL" --label "org.gsm-infra.env=$e" -t "$ENV_TAG" -f "$ENV_DIR/Dockerfile" "$ROOT/environments" \
				> "$CACHE_DIR/logs/env-$e.log" 2>&1 || { fail "image build failed"; tail -n 15 "$CACHE_DIR/logs/env-$e.log" | sed 's/^/       | /'; return 1; }
			ok "built $ENV_TAG"
		fi
		cmd_image verify "$e";;
	verify) # installed packages == lock, exactly (and the sysroot manifest == sysroot.lock)
		[[ -n "$e" ]] || die "usage: ./gsm image verify <environment>"; env_conf "$e"
		docker image inspect "$ENV_TAG" >/dev/null 2>&1 || { fail "$ENV_TAG not built (./gsm image build $e)"; return 1; }
		local bad=0
		docker run --rm --network none "$ENV_TAG" cat /etc/gsm-infra/verify.txt | sed 's/^/       /' || bad=1
		docker run --rm --network none "$ENV_TAG" grep -q '^RESULT OK$' /etc/gsm-infra/verify.txt || bad=1
		(( bad )) && { fail "$ENV_TAG does not match its lock"; return 1; }
		ok "$ENV_TAG matches environments/$e lock files exactly";;
	*) die "usage: ./gsm image list|base|lock <env>|build <env>|verify <env>";;
	esac
}

# ---------------------------------------------------------------- profile build / check (in the profile's container)
container_run() { # script args... : run lib/gsm/<script> in the profile's environment
	env_conf "$PROFILE_ENV"
	docker image inspect "$ENV_TAG" >/dev/null 2>&1 || { fail "$ENV_TAG not built (./gsm image build $PROFILE_ENV)"; return 1; }
	mkdir -p "$PTGT"
	docker run --rm --network none --init \
		--sysctl net.ipv6.conf.all.disable_ipv6=0 --sysctl net.ipv6.conf.lo.disable_ipv6=0 \
		-v "$ROOT:$ROOT:ro" -v "$PTGT:$PTGT" \
		-e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" -e ROOT="$ROOT" -e PTGT="$PTGT" -e PROFILE="$PROFILE" \
		-e BASELINE_DIR="$BASELINE_DIR" -e PROFILE_MODE="$PROFILE_MODE" -e TARGET_CONF="$ROOT/targets/$PROFILE_TARGET.conf" \
		-e RUN_ID="$RUN_ID" -e ENV_TAG="$ENV_TAG" -e WORK="${WORK:-$PTGT}" \
		"$ENV_TAG" bash "$INFRA/$1" "${@:2}"
}

# an overlay run works in its own area, so the profile's baseline stages are never replaced or deleted
overlay_work() { # [overlay specs] -> WORK
	WORK="$PTGT"
	if (( $# )); then WORK="$PTGT/overlays/$(printf '%s_' "$@" | tr -c 'A-Za-z0-9._=-' '-' | sed 's/_$//')"; fi
}

profile_build() { # [--check] [--jobs N] [--with c=path[@ref]] [components]
	local check=0 jobs; jobs="$(nproc 2>/dev/null || echo 2)"; local sel=() with=()
	while (( $# )); do case "$1" in
		--check) check=1; shift;; --jobs|-j) jobs="$2"; shift 2;; --with) with+=("$2"); shift 2;; --with=*) with+=("${1#*=}"); shift;;
		-*) die "build: unknown option $1";; *) sel+=("$1"); shift;; esac; done
	[[ -n "${PROFILE_BLOCKED:-}" ]] && { fail "profile $PROFILE is blocked: $PROFILE_BLOCKED"; return 1; }
	(( ${#sel[@]} )) || read -r -a sel <<<"$PROFILE_COMPONENTS"
	RUN_ID="$(date +%Y%m%dT%H%M%S)-build"
	overlay_work "${with[@]}"
	mkdir -p "$WORK/evidence/$RUN_ID"
	head1 "Profile $PROFILE: $PROFILE_DESCRIPTION"
	echo "       run $RUN_ID | components: ${sel[*]}${with:+ | overlays: ${with[*]}}"
	# 1. sources: verified export of the exact baseline commits (and overlays) into _targets/<profile>/src
	"${PY[@]}" "$INFRA/baseline.py" export --root "$ROOT" --baseline "$PROFILE_BASELINE" --components "${sel[*]}" \
		--cache "$CACHE_DIR" --dest "$WORK/src" --evidence "$WORK/evidence/$RUN_ID" ${with:+--with "${with[*]}"} || return 1
	# 2. build in the container (network off, repository read-only)
	container_run cbuild.sh "$check" "$jobs" "${sel[@]}"
	local rc=$?
	evidence_summary "$WORK/evidence/$RUN_ID"
	return $rc
}

profile_check() { # [--with c=path[@ref]] [components]: static checks (L2) of the profile's (or an overlay's) stage
	local sel=() with=()
	while (( $# )); do case "$1" in
		--with) with+=("$2"); shift 2;; --with=*) with+=("${1#*=}"); shift;;
		-*) die "check: unknown option $1";; *) sel+=("$1"); shift;; esac; done
	RUN_ID="$(date +%Y%m%dT%H%M%S)-check"
	overlay_work "${with[@]}"
	[[ "$WORK" == "$PTGT" || -d "$WORK/stage" ]] || { fail "no overlay build in ${WORK#$ROOT/}: build it first"; return 1; }
	mkdir -p "$WORK/evidence/$RUN_ID"
	head1 "Profile $PROFILE: static ABI + kernel-capability checks (L2)${with:+ | overlays: ${with[*]}}"
	container_run check.sh "${sel[@]}"
	local rc=$?
	evidence_summary "$WORK/evidence/$RUN_ID"
	return $rc
}

# ---------------------------------------------------------------- evidence
evidence_summary() { # dir
	local d="$1" f="$1/results.tsv"
	[[ -f "$f" ]] || { warn "no results recorded in ${d#$ROOT/}"; return 0; }
	echo
	echo "Evidence ${d#$ROOT/}:"
	awk -F'\t' '{n[$2" "$4]++} END{for (k in n) print "  " k ": " n[k]}' "$f" | sort
	echo "  claims allowed by this run (docs/INFRASTRUCTURE.md, validation levels):"
	awk -F'\t' '$4=="PASS"{p[$2]=1} $4=="FAIL"||$4=="BLOCKED"{f[$2]=1}
		END{ if (p["L1"] && !f["L1"]) print "    L1 builds and links against the baseline"; else if (p["L1"]) print "    L1 partially (see failures)";
		     if (p["L2"]) print "    L2 static checks recorded (static only: NOT runtime evidence)";
		     if (p["L3"]) print "    L3 unit tests in the build container (HOST kernel, not the lab kernel)";
		     print "    runtime on laboratory hardware: NOT established (L5 needs the board kit)" }' "$f"
}

cmd_evidence() {
	local sub="${1:-list}"; shift || true; local p="${OPT_PROFILE:-lab-amd64}"; profile_load "$p"
	case "$sub" in
	list) ls -1 "$PTGT/evidence" 2>/dev/null || echo "(no evidence for $p yet)"
		local o; for o in "$PTGT"/overlays/*/; do [[ -d "$o/evidence" ]] && ls -1 "$o/evidence" | sed "s#^#overlay $(basename "$o"): #"; done;;
	show) local r="${1:-$(ls -1 "$PTGT/evidence" 2>/dev/null | tail -1)}"; [[ -n "$r" ]] || die "no evidence for $p"
		cat "$PTGT/evidence/$r/manifest.txt" 2>/dev/null
		column -t -s $'\t' "$PTGT/evidence/$r/results.tsv" 2>/dev/null; evidence_summary "$PTGT/evidence/$r";;
	compare) [[ $# -eq 2 ]] || die "usage: ./gsm --profile P evidence compare <run> <run>"
		diff <(cut -f1-4 "$PTGT/evidence/$1/results.tsv" | sort) <(cut -f1-4 "$PTGT/evidence/$2/results.tsv" | sort) && echo "identical results";;
	*) die "usage: ./gsm --profile P evidence list|show [run]|compare <run> <run>";;
	esac
}

cmd_preserve() { # snapshot DIR | compare A B [--expect RULES]
	"${PY[@]}" "$INFRA/preserve.py" "$1" "${@:2}" ;
}

# ---------------------------------------------------------------- entry
infra_main() {
	OPT_PROFILE=""
	while [[ "${1:-}" == --profile || "${1:-}" == --profile=* ]]; do
		if [[ "$1" == --profile ]]; then OPT_PROFILE="$2"; shift 2; else OPT_PROFILE="${1#*=}"; shift; fi
	done
	local c="${1:-help}"; shift || true
	if [[ -n "$OPT_PROFILE" ]]; then
		profile_load "$OPT_PROFILE"
		if [[ -n "${PROFILE_WORKSPACE:-}" ]]; then echo "profile workspace = the existing commands without --profile"; return 0; fi
		case "$c" in
			build) profile_build "$@"; return;;
			check) profile_check "$@"; return;;
		esac
	fi
	case "$c" in
		profile) cmd_profile "$@";; facts) cmd_facts "$@";; sources) cmd_sources "$@";; image) cmd_image "$@";;
		evidence) cmd_evidence "$@";; preserve) cmd_preserve "$@";;
		build|check) die "$c with a laboratory profile needs --profile <name> (./gsm profile list)";;
		*) die "unknown infrastructure command '$c' (./gsm help)";;
	esac
}
