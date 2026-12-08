# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck shell=bash # run by run_guest_script.sh, which sources no shebang
# Guest script (run with run_guest_script.sh): how long a sequential direct
# IO rewrite of a fragmented btrfs file takes, how many file extent items
# it leaves, and how often it looks up extent maps and allocates data
# extents. It measures "btrfs: do not split COW direct writes at old extent
# boundaries"; it checks no data, so every line is a PASS with the numbers,
# or a FAIL when a step itself failed. Each case runs RUNS times (default
# 3) on a fresh 1 GiB btrfs on the guest's tmpfs, plus one run with the
# ftrace function profiler on for the call counts (not timed).
# Both cases start from the same file: 256 MiB written with 1 MiB direct
# writes, then every other 4 KiB block overwritten with direct IO, so the
# file has 65536 extents of 4 KiB.
#   frag-file  free space is not fragmented. The rewrite is 1 MiB direct
#              writes of the whole file.
#   frag-free  a second file then fills the device with 4 KiB direct writes
#              until ENOSPC, and every other block of it is punched out:
#              the free space is in 4 KiB holes. The rewrite is 1 MiB
#              direct writes of the first 128 MiB of the file.
#   frag-free-1w  as frag-free, but the 128 MiB are rewritten with one
#              direct write, so each short allocation starts a new mapping
#              inside the same write (once, plus the profiled run; the
#              rewrite is stopped after 600 s).
#   frag-free-1w-pa  as frag-free-1w, but 4 KiB are first preallocated past
#              the end of the file (fallocate -k), so the inode has
#              BTRFS_INODE_PREALLOC and the rewrite walks the extent maps
#              ahead of each mapping to find preallocated extents.
# Times: wall clock and system CPU of the xfs_io process (getrusage).
# Run it on the fast kernel flavour: the debug kernel's sanitizers dominate
# the times.
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1200m tmpfs /mnt
IMG=/mnt/btrfs-rewrite.img
RUNS=${RUNS:-3}
FUNCS="btrfs_get_extent btrfs_new_extent_direct btrfs_reserve_extent"
T=/sys/kernel/tracing
mountpoint -q $T || mount -t tracefs nodev $T 2>/dev/null

# Direct IO writes of 4 KiB blocks: "every-other FILE SIZE" overwrites every
# other block of FILE; "fill FILE" appends blocks until the device is full
# and prints the size reached.
pywrite() {
	python3 - "$@" <<'EOF'
import errno, mmap, os, sys
buf = mmap.mmap(-1, 4096)
buf.write(b"\xcd" * 4096)
if sys.argv[1] == "every-other":
    fd = os.open(sys.argv[2], os.O_WRONLY | os.O_DIRECT)
    for off in range(0, int(sys.argv[3]), 8192):
        os.pwrite(fd, buf, off)
else:
    fd = os.open(sys.argv[2], os.O_WRONLY | os.O_CREAT | os.O_DIRECT, 0o644)
    off = 0
    try:
        while True:
            os.pwrite(fd, buf, off)
            off += 4096
    except OSError as e:
        if e.errno != errno.ENOSPC:
            raise
    print(off)
os.close(fd)
EOF
}

# timed CMD...: run CMD, print "WALL SYS" in seconds (getrusage of the child)
timed() {
	python3 - "$@" <<'EOF'
import resource, subprocess, sys, time
t = time.monotonic()
r = subprocess.run(sys.argv[1:], stdout=subprocess.DEVNULL)
wall = time.monotonic() - t
sys_t = resource.getrusage(resource.RUSAGE_CHILDREN).ru_stime
print(f"{wall:.2f} {sys_t:.2f}")
sys.exit(r.returncode)
EOF
}

profile() {	# profile on|off|show
	local f
	case $1 in
	on)
		: > $T/set_ftrace_filter
		for f in $FUNCS; do echo "$f" >> $T/set_ftrace_filter 2>/dev/null; done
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

# FILE: its EXTENT_DATA items in the leaves of the committed fs tree, then
# the keys internal nodes print for them ("leaf items/node keys")
extent_items() {
	local ino dump
	ino=$(stat -c %i "$1")
	umount "$M" &&
	dump=$(btrfs inspect-internal dump-tree -t 5 $IMG)
	echo "$(grep -c "item [0-9]* key ($ino EXTENT_DATA " <<< "$dump")/$(grep "key ($ino EXTENT_DATA " <<< "$dump" | grep -vc "item [0-9]* key")"
	mount -o loop $IMG "$M"
}

run_case() {	# run_case CASE RUN|prof
	local case=$1 run=$2 tag="$1 run$2" size=$((256 << 20)) len out items calls="" fill wall sys bs
	mark "$tag"
	rm -f $IMG; truncate -s 1G $IMG
	if ! mkfs.btrfs -q -f $IMG >/dev/null || ! mount -o loop $IMG "$M"; then
		fail "$tag mkfs/mount"; return
	fi
	if ! xfs_io -f -d -c "pwrite -q -b 1m 0 $size" "$M/f" ||
	   ! pywrite every-other "$M/f" $size; then
		fail "$tag setup"; umount "$M"; return
	fi
	if [ "$case" = frag-free-1w-pa ] &&
	   ! xfs_io -c "falloc -k $size 4k" "$M/f"; then
		fail "$tag falloc"; umount "$M"; return
	fi
	echo "$tag: $(extent_items "$M/f") extent items (leaf/node) before the rewrite"
	len=$size
	if [ "$case" != frag-file ]; then
		btrfs filesystem sync "$M"
		if ! fill=$(pywrite fill "$M/g"); then
			fail "$tag fill"; umount "$M"; return
		fi
		btrfs filesystem sync "$M"
		python3 - "$M/g" "$fill" <<'EOF' || { fail "$tag punch"; umount "$M"; return; }
import ctypes, os, sys
libc = ctypes.CDLL(None, use_errno=True)
libc.fallocate.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_long, ctypes.c_long]
fd = os.open(sys.argv[1], os.O_WRONLY)
for off in range(0, int(sys.argv[2]), 8192):
    # FALLOC_FL_KEEP_SIZE | FALLOC_FL_PUNCH_HOLE
    if libc.fallocate(fd, 3, off, 4096):
        sys.exit(f"fallocate at {off}: {os.strerror(ctypes.get_errno())}")
os.close(fd)
EOF
		len=$((128 << 20))
		echo "$tag: filler $((fill >> 20)) MiB, half of it punched out"
	fi
	btrfs filesystem sync "$M"
	sync; echo 3 > /proc/sys/vm/drop_caches
	[ "$run" = prof ] && profile on
	bs=1m
	case $case in frag-free-1w*) bs=$len;; esac
	if ! out=$(timed timeout 600 xfs_io -d -c "pwrite -q -b $bs 0 $len" "$M/f"); then
		fail "$tag rewrite"
	fi
	if [ "$run" = prof ]; then
		profile off
		calls=", calls:$(profile show)"
	fi
	items=$(extent_items "$M/f")
	read -r wall sys <<< "$out"
	echo "PASS: $tag: $((len >> 20)) MiB in $wall s ($(awk -v s="$len" -v r="$wall" \
		'BEGIN { printf "%.0f", s / 1048576 / r }') MiB/s), sys $sys s, $items extent items$calls"
	umount "$M"
}

for case in frag-file frag-free frag-free-1w frag-free-1w-pa; do
	runs=$RUNS
	case $case in frag-free-1w*) runs=1;; esac
	for run in $(seq 1 "$runs"); do
		run_case $case "$run"
	done
	run_case $case prof
done
rm -f $IMG
dmesg_check
echo "### done"
