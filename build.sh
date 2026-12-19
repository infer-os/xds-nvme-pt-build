#!/bin/bash
# Build p2p_dev.ko for the target kernels listed in targets.json.
# Usage: ./build.sh [--test] [--jobs N] [--target_id ID]...

# Exit on errors and propagate failures through pipelines.
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
MANIFEST="$REPO_ROOT/targets.json"
WORK_ROOT="$REPO_ROOT/work"
KO_ROOT="$REPO_ROOT/ko"
KO_TEST_ROOT="$REPO_ROOT/ko_test"

die()
{
	echo "error: $*" >&2
	exit 1
}

log()
{
	printf '%s\n' "$*"
}

require_tool()
{
	command -v "$1" >/dev/null 2>&1 || die "missing required tool: $1"
}

target_exists()
{
	jq -e --arg id "$1" '.targets[] | select(.id == $id)' "$MANIFEST" >/dev/null
}

target_field()
{
	jq -r --arg id "$1" --arg field "$2" \
		'.targets[] | select(.id == $id) | .[$field]' "$MANIFEST"
}

all_target_ids()
{
	jq -r '.targets[].id' "$MANIFEST"
}

validate_target_id()
{
	# target_id becomes a directory name; allow [A-Za-z0-9._-]
	# but reject '.' and '..'.
	case "$1" in
	. | .. | "" | *[!A-Za-z0-9._-]*)
		die "invalid target id: $1"
		;;
	esac
	target_exists "$1" || die "unknown target: $1"
}

target_failed()
{
	local id=$1 failed_id

	if [ "${#failed[@]}" -eq 0 ]; then
		return 1
	fi
	for failed_id in "${failed[@]}"; do
		if [ "$failed_id" = "$id" ]; then
			return 0
		fi
	done
	return 1
}

find_target_sysroot()
{
	# Find a target-architecture sysroot containing libc for qemu-user.
	local target_arch=$1 candidate libdir
	local -a candidates=()
	local -a libdirs=()

	case "$target_arch" in
	arm64)
		candidates=(
			/usr/aarch64-redhat-linux/sys-root/fc42
			/usr/aarch64-linux-gnu
			/usr/aarch64-linux-gnu/sys-root
			/usr/arm64-linux-gnu
			/usr/aarch64-debian-linux
		)
		libdirs=(lib lib64 usr/lib64 usr/lib/aarch64-linux-gnu)
		;;
	x86_64)
		candidates=(
			/usr/x86_64-redhat-linux/sys-root/fc42
			/usr/x86_64-linux-gnu
			/usr/x86_64-linux-gnu/sys-root
			/usr/x86_64-debian-linux
		)
		libdirs=(lib lib64 usr/lib64 usr/lib/x86_64-linux-gnu)
		;;
	*)
		return 1
		;;
	esac

	# Distros place target libc in different subdirectories under the sysroot.
	for candidate in "${candidates[@]}"; do
		[ -n "$candidate" ] || continue
		for libdir in "${libdirs[@]}"; do
			if [ -e "$candidate/$libdir/libc.so.6" ]; then
				printf '%s\n' "$candidate"
				return 0
			fi
		done
	done
	return 1
}

detect_cpu_count()
{
	# Return a usable CPU core count, trying common Linux interfaces.
	local jobs=""

	if command -v nproc >/dev/null 2>&1; then
		jobs=$(nproc 2>/dev/null || true)
	fi
	# Clear invalid results so the next fallback source is tried.
	case "$jobs" in
	"" | *[!0-9]* | 0)
		jobs=""
		;;
	esac

	if [ -z "$jobs" ] && command -v getconf >/dev/null 2>&1; then
		jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)
	fi
	case "$jobs" in
	"" | *[!0-9]* | 0)
		jobs=""
		;;
	esac

	if [ -z "$jobs" ] && [ -r /proc/cpuinfo ]; then
		jobs=$(grep -c '^processor[[:space:]]*:' /proc/cpuinfo 2>/dev/null || true)
	fi
	# Fall back to 4 cores if no detection method produced a valid count.
	case "$jobs" in
	"" | *[!0-9]* | 0)
		jobs=4
		;;
	esac

	printf '%s\n' "$jobs"
}

check_required_tools()
{
	local tool

	# Tools used by package download, extraction and kbuild.
	for tool in jq curl sha256sum make modinfo git tar zstd ar rpm2cpio cpio; do
		require_tool "$tool"
	done
	[ -f "$MANIFEST" ] || die "missing target list: $MANIFEST"
}

setup_host_build()
{
	# Normalize uname -m to the architecture names used in targets.json.
	HOST_ARCH=$(uname -m)
	case "$HOST_ARCH" in
	aarch64 | arm64)
		HOST_ARCH=arm64
		;;
	x86_64 | amd64)
		HOST_ARCH=x86_64
		;;
	esac

	# HOSTCC/HOSTCXX only compile host helper tools such as fixdep/modpost.
	# Compiler settings for p2p_dev.ko are set in setup_target_build.
	if [ -z "${HOSTCC:-}" ]; then
		if command -v gcc-14 >/dev/null 2>&1; then
			HOSTCC=gcc-14
		else
			HOSTCC=gcc
		fi
	fi
	if [ -z "${HOSTCXX:-}" ]; then
		case "$HOSTCC" in
		gcc-14)
			HOSTCXX=g++-14
			;;
		*)
			HOSTCXX=g++
			;;
		esac
	fi
	require_tool "$HOSTCC"
	# Keep the build running when no host C++ compiler is installed.
	if ! command -v "$HOSTCXX" >/dev/null 2>&1; then
		HOSTCXX=$HOSTCC
	fi
	HOSTCFLAGS=${HOSTCFLAGS:--fcommon}
	# Use half of the detected CPUs by default, with a floor of 4.
	if [ -z "${BUILD_JOBS:-}" ]; then
		BUILD_JOBS=$(detect_cpu_count)
		BUILD_JOBS=$((BUILD_JOBS / 2))
		[ "$BUILD_JOBS" -ge 4 ] || BUILD_JOBS=4
	fi
}

setup_submodule()
{
	local XDS_REL XDS_PIN

	XDS_REL=$(jq -r '.xds.path' "$MANIFEST")
	XDS_PIN=$(jq -r '.xds.commit' "$MANIFEST")
	XDS_DIR="$REPO_ROOT/$XDS_REL"
	# Use the pinned commit unless the caller explicitly overrides it.
	XDS_COMMIT_USE=${XDS_COMMIT:-$XDS_PIN}

	# Initialize the submodule automatically when it is not checked out.
	# Check XDS_DIR/.git because git -C on an empty directory uses the parent repo.
	if [ ! -e "$XDS_DIR/.git" ]; then
		log "initializing submodule: $XDS_REL"
		git -C "$REPO_ROOT" submodule update --init --recursive -- "$XDS_REL" ||
			die "failed to initialize submodule $XDS_REL"
	fi
	[ -e "$XDS_DIR/.git" ] ||
		die "submodule $XDS_REL is not initialized"

	# Fetch once if the requested commit is not available locally.
	if ! git -C "$XDS_DIR" cat-file -e "$XDS_COMMIT_USE^{commit}" 2>/dev/null; then
		log "fetching XDS commit: $XDS_COMMIT_USE"
		git -C "$XDS_DIR" fetch origin ||
			die "failed to fetch XDS submodule commit $XDS_COMMIT_USE"
	fi
	git -C "$XDS_DIR" cat-file -e "$XDS_COMMIT_USE^{commit}" 2>/dev/null ||
		die "XDS commit not found in submodule: $XDS_COMMIT_USE"

	# Without an override, check out the pinned commit if HEAD differs.
	if [ -z "${XDS_COMMIT:-}" ] &&
	   [ "$(git -C "$XDS_DIR" rev-parse HEAD)" != "$XDS_PIN" ]; then
		git -C "$XDS_DIR" checkout --detach "$XDS_PIN" >/dev/null 2>&1 ||
			die "failed to check out pinned XDS commit $XDS_PIN; check submodule local changes"
	fi
}

setup_target_build()
{
	# Set expected vermagic arch, cross compiler, qemu program and sysroot.
	local target_arch=$1 default_cross qemu_program binfmt_entry

	case "$target_arch" in
	arm64)
		TARGET_VERMAGIC_ARCH=aarch64
		default_cross=aarch64-linux-gnu-
		qemu_program=qemu-aarch64-static
		binfmt_entry=/proc/sys/fs/binfmt_misc/qemu-aarch64
		;;
	x86_64)
		TARGET_VERMAGIC_ARCH=x86_64
		default_cross=x86_64-linux-gnu-
		qemu_program=qemu-x86_64-static
		binfmt_entry=/proc/sys/fs/binfmt_misc/qemu-x86_64
		;;
	*)
		die "unsupported target architecture: $target_arch"
		;;
	esac

	# Standard kbuild prefix for target tools, e.g. aarch64-linux-gnu-.
	CROSS_COMPILE=${CROSS_COMPILE:-}

	# Same architecture as host: compile natively without qemu.
	if [ "$HOST_ARCH" = "$target_arch" ]; then
		return 0
	fi

	# Cross build: locate compiler, qemu and the target sysroot.
	if [ -z "$CROSS_COMPILE" ] && command -v "${default_cross}gcc" >/dev/null 2>&1; then
		CROSS_COMPILE=$default_cross
	fi
	[ -n "$CROSS_COMPILE" ] ||
		die "no $target_arch cross compiler found; set CROSS_COMPILE"
	require_tool "${CROSS_COMPILE}gcc"
	require_tool "$qemu_program"
	# binfmt_misc runs the qemu handler automatically if it is registered.
	[ -e "$binfmt_entry" ] ||
		die "$qemu_program binfmt_misc handler is not registered ($binfmt_entry)"
	# Use the user sysroot if set; otherwise auto-detect one.
	if [ -z "${QEMU_LD_PREFIX:-}" ]; then
		if ! QEMU_LD_PREFIX=$(find_target_sysroot "$target_arch"); then
			die "no $target_arch sysroot found; set QEMU_LD_PREFIX"
		fi
	fi
	export QEMU_LD_PREFIX
}

file_size()
{
	stat -c %s -- "$1"
}

file_sha256()
{
	sha256sum -- "$1" | awk '{print $1}'
}

verify_package()
{
	# Check an existing package against its pinned size and SHA256.
	local path=$1 size=$2 sha=$3

	[ -f "$path" ] || return 1
	[ "$(file_size "$path")" = "$size" ] || return 1
	[ "$(file_sha256 "$path")" = "$sha" ] || return 1
}

download_url()
{
	# Retry downloads; resume only on the first attempt, then restart.
	local url=$1 part=$2 attempt

	for attempt in 1 2 3; do
		if [ -s "$part" ] && [ "$attempt" -eq 1 ]; then
			if curl --fail --location --silent --show-error \
				--retry 5 --retry-delay 3 --retry-connrefused \
				--retry-all-errors --connect-timeout 20 \
				--continue-at - --output "$part" "$url"; then
				return 0
			fi
		else
			if curl --fail --location --silent --show-error \
				--retry 5 --retry-delay 3 --retry-connrefused \
				--retry-all-errors --connect-timeout 20 \
				--output "$part" "$url"; then
				return 0
			fi
		fi
		sleep 2
	done
	return 1
}

fetch_package()
{
	local pkg_path=$1 pkg_size=$2 pkg_sha=$3 pkg_rel=$4
	shift 4
	local -a urls=("$@")
	local part="$pkg_path.part"
	local url got_size got_sha

	mkdir -p "$(dirname "$pkg_path")"

	# Reuse a cached package only if it matches the manifest.
	if verify_package "$pkg_path" "$pkg_size" "$pkg_sha"; then
		log "ok $pkg_rel"
		return 0
	fi
	if [ -f "$pkg_path" ]; then
		log "invalid cached package, fetching: $pkg_rel"
	else
		log "fetching: $pkg_rel"
	fi

	# A complete .part left by an interrupted run can be promoted directly.
	if [ -f "$part" ] && verify_package "$part" "$pkg_size" "$pkg_sha"; then
		mv -f -- "$part" "$pkg_path"
		log "ok $pkg_rel"
		return 0
	fi

	# Try each URL in order; verify before replacing the cached file.
	for url in "${urls[@]}"; do
		log "  url: $url"
		if download_url "$url" "$part"; then
			got_size=$(file_size "$part")
			got_sha=$(file_sha256 "$part")
			if [ "$got_size" = "$pkg_size" ] && [ "$got_sha" = "$pkg_sha" ]; then
				mv -f -- "$part" "$pkg_path"
				log "ok $pkg_rel"
				return 0
			fi
			die "package check failed for $pkg_rel: expected $pkg_size bytes sha256 $pkg_sha, got $got_size bytes sha256 $got_sha"
		fi
	done
	die "failed to download $pkg_rel"
}

fetch_target_packages()
{
	local id=$1 count i pkg_rel pkg_size pkg_sha mirror_url
	local -a urls=()

	count=$(jq -r --arg id "$id" \
		'.targets[] | select(.id == $id) | .packages | length' "$MANIFEST")
	for ((i = 0; i < count; i++)); do
		pkg_rel=$(jq -r --arg id "$id" --argjson i "$i" \
			'.targets[] | select(.id == $id) | .packages[$i].path' "$MANIFEST")
		pkg_size=$(jq -r --arg id "$id" --argjson i "$i" \
			'.targets[] | select(.id == $id) | .packages[$i].size' "$MANIFEST")
		pkg_sha=$(jq -r --arg id "$id" --argjson i "$i" \
			'.targets[] | select(.id == $id) | .packages[$i].sha256' "$MANIFEST")
		mapfile -t urls < <(jq -r --arg id "$id" --argjson i "$i" \
			'.targets[] | select(.id == $id) | .packages[$i].urls[]' "$MANIFEST")
		if [ -n "${PACKAGE_MIRROR_URL:-}" ]; then
			mirror_url="${PACKAGE_MIRROR_URL%/}/$(basename "$pkg_rel")"
			urls=("$mirror_url" "${urls[@]}")
		fi
		fetch_package "$REPO_ROOT/$pkg_rel" "$pkg_size" "$pkg_sha" \
			"$pkg_rel" "${urls[@]}"
	done
}

# Remove a temporary extraction directory if the script exits early.
TMP_EXTRACT_DIR=""
cleanup_extract_tmp()
{
	if [ -n "$TMP_EXTRACT_DIR" ] && [ -d "$TMP_EXTRACT_DIR" ]; then
		rm -rf -- "$TMP_EXTRACT_DIR"
	fi
}

extract_target()
{
	local id=$1 ksrc_rel kernel_release kernel_root marker
	local expected_marker count i pkg_rel pkg_size pkg_sha fmt pkg member
	local got_release

	ksrc_rel=$(target_field "$id" ksrc)
	kernel_release=$(target_field "$id" kernel_release)
	kernel_root="$WORK_ROOT/kernel_tree/$id"
	marker="$kernel_root/.xds-target"
	expected_marker=$(jq -r --arg id "$id" \
		'.targets[] | select(.id == $id) | [.packages[].sha256] | join(",")' "$MANIFEST")

	# Reuse an unpacked tree only while the package hashes still match.
	if [ -f "$marker" ] && [ "$(cat "$marker")" = "$expected_marker" ] &&
	   [ -f "$kernel_root/$ksrc_rel/Makefile" ]; then
		KSRC_PATH="$kernel_root/$ksrc_rel"
		return 0
	fi

	# Verify every package again before extracting it.
	count=$(jq -r --arg id "$id" \
		'.targets[] | select(.id == $id) | .packages | length' "$MANIFEST")
	for ((i = 0; i < count; i++)); do
		pkg_rel=$(jq -r --arg id "$id" --argjson i "$i" \
			'.targets[] | select(.id == $id) | .packages[$i].path' "$MANIFEST")
		pkg_size=$(jq -r --arg id "$id" --argjson i "$i" \
			'.targets[] | select(.id == $id) | .packages[$i].size' "$MANIFEST")
		pkg_sha=$(jq -r --arg id "$id" --argjson i "$i" \
			'.targets[] | select(.id == $id) | .packages[$i].sha256' "$MANIFEST")
		pkg="$REPO_ROOT/$pkg_rel"
		[ -f "$pkg" ] || die "missing package: $pkg_rel"
		[ "$(file_size "$pkg")" = "$pkg_size" ] ||
			die "package size mismatch: $pkg_rel"
		[ "$(file_sha256 "$pkg")" = "$pkg_sha" ] ||
			die "package checksum mismatch: $pkg_rel"
	done

	# Extract into a temporary directory, then swap it into place.
	mkdir -p "$WORK_ROOT/kernel_tree"
	TMP_EXTRACT_DIR=$(mktemp -d "$WORK_ROOT/kernel_tree/.tmp-$id.XXXXXX")
	trap cleanup_extract_tmp EXIT

	for ((i = 0; i < count; i++)); do
		pkg_rel=$(jq -r --arg id "$id" --argjson i "$i" \
			'.targets[] | select(.id == $id) | .packages[$i].path' "$MANIFEST")
		fmt=$(jq -r --arg id "$id" --argjson i "$i" \
			'.targets[] | select(.id == $id) | .packages[$i].format' "$MANIFEST")
		pkg="$REPO_ROOT/$pkg_rel"

		log "extracting: $pkg_rel" >&2
		case "$fmt" in
		rpm)
			rpm2cpio "$pkg" | (cd "$TMP_EXTRACT_DIR" && cpio -idm --quiet) ||
				die "failed to extract $pkg_rel"
			;;
		deb)
			member=$(ar t "$pkg" | grep -E '^data\.tar(\.(zst|xz|gz))?$' | head -n 1 || true)
			[ -n "$member" ] || die "missing data.tar member in $pkg_rel"
			case "$member" in
			*.zst)
				ar p "$pkg" "$member" | tar --zstd -xf - -C "$TMP_EXTRACT_DIR" --no-same-owner
				;;
			*.xz)
				ar p "$pkg" "$member" | tar -xJf - -C "$TMP_EXTRACT_DIR" --no-same-owner
				;;
			*.gz)
				ar p "$pkg" "$member" | tar -xzf - -C "$TMP_EXTRACT_DIR" --no-same-owner
				;;
			*)
				ar p "$pkg" "$member" | tar -xf - -C "$TMP_EXTRACT_DIR" --no-same-owner
				;;
			esac
			;;
		*)
			die "unsupported package format for $pkg_rel: $fmt"
			;;
		esac
	done

	# Confirm the package contains the kernel tree expected by the manifest.
	[ -f "$TMP_EXTRACT_DIR/$ksrc_rel/Makefile" ] ||
		die "KSRC not found after extraction: $ksrc_rel"
	got_release=$(cat "$TMP_EXTRACT_DIR/$ksrc_rel/include/config/kernel.release")
	[ "$got_release" = "$kernel_release" ] ||
		die "kernel release mismatch for $id: expected $kernel_release, got $got_release"

	# Store package hashes so a changed manifest forces re-extraction.
	printf '%s\n' "$expected_marker" > "$TMP_EXTRACT_DIR/.xds-target"
	if [ -e "$kernel_root" ]; then
		rm -rf -- "$kernel_root"
	fi
	mv -- "$TMP_EXTRACT_DIR" "$kernel_root"
	TMP_EXTRACT_DIR=""
	KSRC_PATH="$kernel_root/$ksrc_rel"
}

export_src()
{
	# Export the pinned commit, ignoring local working tree changes.
	local dest=$1

	rm -rf -- "$dest"
	mkdir -p "$dest"
	git -C "$XDS_DIR" archive "$XDS_COMMIT_USE" | tar -xf - -C "$dest"
}

run_build()
{
	# Run one kbuild target and save the full output in the log.
	local id=$1 ksrc=$2 src=$3 log=$4 target=$5
	shift 5

	if ! make -C "$ksrc" M="$src" "${MAKE_ARGS[@]}" "$@" "$target" >"$log" 2>&1; then
		echo "build failed for $id, log tail:" >&2
		tail -n 60 "$log" >&2 || true
		return 1
	fi
}

build_target()
{
	local id=$1 test_mode=$2
	local distro kernel_release flavor target_arch ksrc
	local ko_dir test_ko_dir driver_dir driver_log crc_dir
	local stub_log crc_log
	local module_name vermagic vermagic_release

	distro=$(target_field "$id" distro)
	kernel_release=$(target_field "$id" kernel_release)
	flavor=$(target_field "$id" flavor)
	target_arch=$(target_field "$id" target_arch)
	setup_target_build "$target_arch"

	extract_target "$id"
	ksrc=$KSRC_PATH

	mkdir -p "$WORK_ROOT/driver_build" "$WORK_ROOT/logs" "$KO_ROOT"
	ko_dir="$KO_ROOT/$id"
	test_ko_dir="$KO_TEST_ROOT/$id"
	driver_dir="$WORK_ROOT/driver_build/$id"
	driver_log="$WORK_ROOT/logs/$id.log"
	crc_dir="$WORK_ROOT/driver_build/$id-crc"
	stub_log="$WORK_ROOT/logs/$id-stub.log"
	crc_log="$WORK_ROOT/logs/$id-crc.log"
	# Rebuild from scratch so stale modules never remain in the output.
	rm -rf -- "$ko_dir"
	if [ "$test_mode" -eq 1 ]; then
		rm -rf -- "$test_ko_dir"
	fi

	# Older kernel Makefiles mistake command-line assignments containing "s"
	# for make -s and switch to silent output. Force quiet_ so logs are useful.
	MAKE_ARGS=(
		"KERNEL_FLAVOR=$flavor"
		"ARCH=$target_arch"
		"HOSTCC=$HOSTCC"
		"HOSTCXX=$HOSTCXX"
		"HOSTCFLAGS=$HOSTCFLAGS"
		"quiet=quiet_"
		"-j$BUILD_JOBS"
	)
	if [ -n "$CROSS_COMPILE" ]; then
		MAKE_ARGS+=("CROSS_COMPILE=$CROSS_COMPILE")
	fi

	export_src "$driver_dir"
	run_build "$id" "$ksrc" "$driver_dir" "$driver_log" p2p_dev.ko

	[ -f "$driver_dir/p2p_dev.ko" ] || die "p2p_dev.ko was not produced for $id"
	mkdir -p "$ko_dir"
	cp -- "$driver_dir/p2p_dev.ko" "$ko_dir/p2p_dev.ko"

	# Confirm the compiled module matches the requested kernel and arch.
	module_name=$(modinfo -F name "$ko_dir/p2p_dev.ko")
	[ "$module_name" = p2p_dev ] || die "unexpected module name for $id: $module_name"
	vermagic=$(modinfo -F vermagic "$ko_dir/p2p_dev.ko")
	vermagic_release=${vermagic%% *}
	[ "$vermagic_release" = "$kernel_release" ] ||
		die "vermagic mismatch for $id: expected $kernel_release, got $vermagic"
	case " $vermagic " in
	*" $TARGET_VERMAGIC_ARCH "*)
		;;
	*)
		die "vermagic architecture mismatch for $id: expected $TARGET_VERMAGIC_ARCH, got $vermagic"
		;;
	esac

	# Keep test-only modules out of the normal customer output directory.
	if [ "$test_mode" -eq 1 ]; then
		mkdir -p "$test_ko_dir"
		run_build "$id" "$ksrc" "$driver_dir" "$stub_log" stub.ko
		[ -f "$driver_dir/stub.ko" ] || die "stub.ko was not produced for $id"
		cp -- "$driver_dir/stub.ko" "$test_ko_dir/stub.ko"

		export_src "$crc_dir"
		run_build "$id" "$ksrc" "$crc_dir" "$crc_log" \
			p2p_dev.ko "KCFLAGS=-DCALC_CRC32"
		[ -f "$crc_dir/p2p_dev.ko" ] || die "CRC p2p_dev.ko was not produced for $id"
		cp -- "$crc_dir/p2p_dev.ko" "$test_ko_dir/p2p_dev-crc.ko"
	fi

	log "built $id: $distro ($kernel_release)"
	log "  output: $ko_dir/p2p_dev.ko"
	if [ "$test_mode" -eq 1 ]; then
		log "  test artifacts: $test_ko_dir/{p2p_dev-crc.ko,stub.ko}"
	fi
}

usage()
{
	cat <<EOF
Usage: ./build.sh [--test] [--jobs N] [--target_id ID]...
  --test          also build p2p_dev-crc.ko and stub.ko under ko_test/
  --jobs N        make parallelism per target, default half of CPU cores, min 4
  --target_id ID  build only this target; repeat for multiple targets
  no --target_id  build all targets listed in targets.json
EOF
}

# Parse options and collect target IDs from --target_id.
test_mode=0
targets=()
while [ "$#" -gt 0 ]; do
	case "$1" in
	--test)
		test_mode=1
		;;
	--jobs)
		[ "$#" -ge 2 ] || die "--jobs requires a value"
		BUILD_JOBS=$2
		shift
		;;
	--jobs=*)
		BUILD_JOBS=${1#--jobs=}
		;;
	--target_id)
		[ "$#" -ge 2 ] || die "--target_id requires a value"
		targets+=("$2")
		shift
		;;
	--target_id=*)
		targets+=("${1#--target_id=}")
		;;
	-h | --help)
		usage
		exit 0
		;;
	*)
		die "unexpected argument: $1 (use --help for usage)"
		;;
	esac
	shift
done

check_required_tools
setup_host_build
setup_submodule

# No --target_id means build every target in targets.json.
if [ "${#targets[@]}" -eq 0 ]; then
	mapfile -t targets < <(all_target_ids)
fi

# Validate all target IDs, including entries read from the manifest.
for id in "${targets[@]}"; do
	validate_target_id "$id"
done

mkdir -p "$WORK_ROOT" "$KO_ROOT"

# Preflight target tools before downloading packages. Each check runs in a
# subshell, so build_target calls setup_target_build again in its own
# subshell to get the target values.
for id in "${targets[@]}"; do
	(setup_target_build "$(target_field "$id" target_arch)")
done

for id in "${targets[@]}"; do
	fetch_target_packages "$id"
done

failed=()

# Build each target in a subshell so one failure does not stop the rest.
for id in "${targets[@]}"; do
	log ""
	log "=== $id ==="
	if ! (set -e; build_target "$id" "$test_mode"); then
		failed+=("$id")
	fi
done

# Print a concise summary table.
log ""
log "=== summary ==="
summary=()
summary+=("$(printf 'distro\tkernel_release\tstatus')")
for id in "${targets[@]}"; do
	status=OK
	if target_failed "$id"; then
		status=FAILED
	fi
	summary+=("$(printf '%s\t%s\t%s' \
		"$(target_field "$id" distro)" \
		"$(target_field "$id" kernel_release)" "$status")")
done

if command -v column >/dev/null 2>&1; then
	printf '%s\n' "${summary[@]}" | column -t -s $'\t'
else
	printf '%s\n' "${summary[@]}"
fi

if [ "${#failed[@]}" -ne 0 ]; then
	die "failed targets: ${failed[*]}"
fi
log "all targets built: ${#targets[@]}"
