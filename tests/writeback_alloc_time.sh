# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): how long fsync() takes to
# write back a large buffered write into new space, and how many extents
# the file gets. It compares ways of mapping delalloc clusters at writeback
# (one mapping per dirty range, or up to the end of the dirty folios); it
# checks no data, so every line is a PASS with the numbers, or a FAIL when a
# step itself failed. Each case runs RUNS times (default 3) on a fresh
# volume at 512 B, 4 KiB and 64 KiB clusters, with dirty limits raised so
# that all of the data is still dirty when fsync() starts.
#   seq   a new 384 MiB file written with 1 MiB pwrite()s
#   frag  the same after 2048 files of 64 KiB were written and every other
#         one deleted, so the free space is in 64 KiB pieces
# Run it on the fast kernel flavour: the debug kernel's sanitizers dominate
# the times.
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/wb-time.img
RUNS=${RUNS:-3}
sysctl -q -w vm.dirty_bytes=2147483648 vm.dirty_background_bytes=2147483648 \
	vm.dirty_expire_centisecs=360000 vm.dirty_writeback_centisecs=0
ms() { echo $(($(date +%s%N) / 1000000)); }

run_case() {	# run_case CASE CLUSTER RUN
	local case=$1 cs=$2 run=$3 tag="$1 c$2 run$3" i t0 t1 ext
	mark "$tag"
	rm -f $IMG; truncate -s 768M $IMG
	if ! mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 ||
	   ! mount -i -t ntfs -o loop $IMG "$M"; then
		fail "$tag mkntfs/mount"; return
	fi
	if [ "$case" = frag ]; then
		mkdir "$M/fill"
		for i in $(seq 1 2048); do
			head -c 65536 /dev/zero > "$M/fill/$i" || break
		done
		sync
		for i in $(seq 1 2 2048); do rm -f "$M/fill/$i"; done
		sync
	fi
	xfs_io -f -c "pwrite -q -b 1m 0 384m" "$M/f" || { fail "$tag write"; umount "$M"; return; }
	t0=$(ms)
	xfs_io -c fsync "$M/f" || fail "$tag fsync"
	t1=$(ms)
	ext=$(xfs_io -c "fiemap" "$M/f" 2>/dev/null | grep -c -v -E ':$|hole')
	echo "PASS: $tag: fsync $((t1 - t0)) ms, $ext extents"
	umount "$M"
	run_ntfsck $IMG "$case-c$cs-$run"
}

for cs in 512 4096 65536; do
	for run in $(seq 1 "$RUNS"); do
		run_case seq "$cs" "$run"
		run_case frag "$cs" "$run"
	done
done
rm -f $IMG
dmesg_check
echo "### done"
