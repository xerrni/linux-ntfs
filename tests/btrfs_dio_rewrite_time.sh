# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck shell=bash # run by run_guest_script.sh, which sources no shebang
# Guest script (run with run_guest_script.sh): how long a sequential direct
# IO rewrite of a fragmented btrfs file takes, how many file extent items
# it leaves, and how often it calls btrfs_get_extent() and the allocator.
# It measures "btrfs: do not split COW direct writes at old extent
# boundaries"; it checks no data, so every line is a PASS with the numbers,
# or a FAIL when a step itself failed. Each case runs RUNS times (default
# 3) on a fresh 1 GiB btrfs on the guest's tmpfs, plus one run with the
# ftrace function profiler on for the call counts (not timed).
#   frag-file  a 256 MiB file written with 1 MiB direct writes, then every
#              other 4 KiB block overwritten with direct IO; free space is
#              not fragmented. The rewrite is 1 MiB direct writes of the
#              whole file.
#   frag-free  the device filled with 4 KiB direct writes that alternate
#              between two files until ENOSPC, then one file deleted: the
#              other file has 4 KiB extents and the free space is in 4 KiB
#              holes. The rewrite is 1 MiB direct writes of its first half.
# Times: wall clock and system CPU of the xfs_io process (bash time).
# Run it on the fast kernel flavour: the debug kernel's sanitizers dominate
# the times.
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1200m tmpfs /mnt
IMG=/mnt/btrfs-rewrite.img
RUNS=${RUNS:-3}
FUNCS="btrfs_get_extent btrfs_reserve_extent find_free_extent"
T=/sys/kernel/tracing
mountpoint -q $T || mount -t tracefs nodev $T 2>/dev/null

# Direct IO writes of 4 KiB blocks: "every-other FILE SIZE" overwrites every
# other block of FILE; "interleave A B" writes A and B block by block until
# the device is full.
pywrite() {
	python3 - "$@" <<'EOF'
import errno, mmap, os, sys
buf = mmap.mmap(-1, 4096)
buf.write(b"\xcd" * 4096)
if sys.argv[1] == "every-other":
    fd = os.open(sys.argv[2], os.O_WRONLY | os.O_DIRECT)
    for off in range(0, int(sys.argv[3]), 8192):
        os.pwrite(fd, buf, off)
    os.close(fd)
else:
    fds = [os.open(p, os.O_WRONLY | os.O_CREAT | os.O_DIRECT, 0o644)
           for p in sys.argv[2:4]]
    off = 0
    try:
        while True:
            for fd in fds:
                os.pwrite(fd, buf, off)
            off += 4096
    except OSError as e:
        if e.errno != errno.ENOSPC:
            raise
    print(off)
EOF
}

profile() {	# profile on|off|show
	case $1 in
	on)
		echo "$FUNCS" | tr ' ' '\n' > $T/set_ftrace_filter 2>/dev/null
		echo 0 > $T/function_profile_enabled
		echo 1 > $T/function_profile_enabled;;
	off)
		echo 0 > $T/function_profile_enabled;;
	show)	# total hits per function over all CPUs
		cat $T/trace_stat/function* 2>/dev/null |
			awk -v f="$FUNCS" 'BEGIN { n = split(f, w, " ") }
			     { h[$1] += $2 }
			     END { for (i = 1; i <= n; i++) printf " %s=%d", w[i], h[w[i]] }';;
	esac
}

extent_items() {	# FILE: its EXTENT_DATA items in the committed fs tree
	local ino
	ino=$(stat -c %i "$1")
	umount "$M" &&
	btrfs inspect-internal dump-tree -t 5 $IMG | grep -c "key ($ino EXTENT_DATA "
	mount -o loop $IMG "$M"
}

run_case() {	# run_case CASE RUN|prof
	local case=$1 run=$2 tag="$1 run$2" size wall sys out items calls=""
	mark "$tag"
	rm -f $IMG; truncate -s 1G $IMG
	if ! mkfs.btrfs -q -f $IMG >/dev/null || ! mount -o loop $IMG "$M"; then
		fail "$tag mkfs/mount"; return
	fi
	if [ "$case" = frag-file ]; then
		size=$((256 << 20))
		if ! xfs_io -f -d -c "pwrite -q -b 1m 0 $size" "$M/f" ||
		   ! pywrite every-other "$M/f" $size; then
			fail "$tag setup"; umount "$M"; return
		fi
	else
		size=$(pywrite interleave "$M/f" "$M/g") ||
			{ fail "$tag setup"; umount "$M"; return; }
		rm -f "$M/g"
		size=$((size / 2 / 1048576 * 1048576))
	fi
	btrfs filesystem sync "$M"
	sync; echo 3 > /proc/sys/vm/drop_caches
	[ "$run" = prof ] && profile on
	TIMEFORMAT='%R %S'
	out=$( { time xfs_io -d -c "pwrite -q -b 1m 0 $size" "$M/f" >/dev/null; } 2>&1 ) ||
		fail "$tag rewrite: $out"
	if [ "$run" = prof ]; then
		profile off
		calls=", calls:$(profile show)"
	fi
	items=$(extent_items "$M/f")
	read -r wall sys <<< "$out"
	echo "PASS: $tag: $((size >> 20)) MiB in $wall s ($(awk -v s="$size" -v r="$wall" \
		'BEGIN { printf "%.0f", s / 1048576 / r }') MiB/s), sys $sys s, $items extent items$calls"
	umount "$M"
}

for case in frag-file frag-free; do
	for run in $(seq 1 "$RUNS"); do
		run_case $case "$run"
	done
	run_case $case prof
done
rm -f $IMG
dmesg_check
echo "### done"
