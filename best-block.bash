#!/bin/bash
set -euo pipefail

# Finds the dd block size that writes fastest to the filesystem holding DIR
# (default: the current directory). Every block size writes the same amount,
# BEST_BLOCK_MIB MiB (default 512), and is timed through fdatasync, so the
# page cache cannot flatter the result.
#
# Run it as root so the page cache is dropped between runs; otherwise that
# step is skipped with a warning. Linux only.
#
# Usage: best-block.bash [DIR]

if [ "$(uname -s)" != Linux ]; then
	echo "Error: this script only runs on Linux." >&2
	exit 1
fi

for cmd in dd df stat; do
	command -v "$cmd" >/dev/null || {
		echo "Error: required command not found: $cmd" >&2
		exit 1
	}
done

DIR="${1:-.}"
TOTAL_MIB="${BEST_BLOCK_MIB:-512}"
TEST_BLOCK_SIZES=(256 512 1024 2048 4096 8192 16384 32768 65536 131072 262144)

fail() {
	echo "Error: $*" >&2
	exit 1
}

[[ -d $DIR && -w $DIR ]] || fail "${DIR} is not a writable directory."
[[ $TOTAL_MIB =~ ^[1-9][0-9]*$ ]] || fail "BEST_BLOCK_MIB must be a positive whole number."

# A RAM-backed filesystem (such as a tmpfs /tmp) would measure memory, and
# the test file would take up that memory while it ran.
fstype="$(stat -f -c %T "$DIR")"
case "$fstype" in
tmpfs | ramfs)
	fail "${DIR} is on ${fstype}, which measures memory rather than a disk; pick a directory on the disk to test."
	;;
esac

# Leave 64 MiB spare beyond the test file.
free_kb="$(df -Pk "$DIR" | awk 'NR == 2 { print $4 }')"
if ((free_kb < TOTAL_MIB * 1024 + 65536)); then
	fail "not enough free space in ${DIR} for a ${TOTAL_MIB} MiB test file."
fi

drop_caches=true
if ((EUID != 0)); then
	echo "Warning: not running as root, so the page cache is not dropped between runs." >&2
	drop_caches=false
fi

OF="$(mktemp "${DIR%/}/best-block.XXXXXXXX")"
trap 'rm -f "$OF"' EXIT

total=$((TOTAL_MIB * 1048576))
best_bs=0
best_rate=0
echo "Writing ${TOTAL_MIB} MiB per block size to ${OF}"
printf '%8s  %8s\n' "block" "MB/s"
for bs in "${TEST_BLOCK_SIZES[@]}"; do
	if $drop_caches; then
		sync
		echo 3 >/proc/sys/vm/drop_caches
	fi
	start="$(date +%s%N)"
	dd if=/dev/zero of="$OF" bs="$bs" count=$((total / bs)) conv=fdatasync status=none
	end="$(date +%s%N)"

	# Bytes per nanosecond is GB/s; times 1000 gives MB/s.
	ns=$((end - start))
	((ns > 0)) || ns=1
	rate=$((total * 1000 / ns))
	printf '%8s  %8s\n' "$bs" "$rate"
	if ((rate > best_rate)); then
		best_rate=$rate
		best_bs=$bs
	fi
done

echo "Fastest block size: ${best_bs} (${best_rate} MB/s)"
