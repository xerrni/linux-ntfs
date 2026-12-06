# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a buffered write into a hole
# below initialized_size whose copy stops 512 bytes into a page (PROT_NONE
# source), with writeback and fadvise(DONTNEED) of the range before the
# write's ->iomap_end(): the rest of the cluster must read as zeroes, not
# as the old contents of the reused clusters. Needs the kernel debug patch
# patches/debug-short-copy-delay.diff, which holds ->iomap_end() for 3 s
# after a short copy; without it the window is too narrow to hit. For each
# cluster size: short_copy_wb_drop (C, built by make -C tests), then
# ntfsck -n. The free space is filled with 0xab first, so that every new
# cluster holds old data.
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/shortwb.img
BIN=$HARNESS/short_copy_wb_drop
[ -x "$BIN" ] || { fail "build $BIN on the host first"; exit 0; }
for cs in 512 2048 4096 16384 65536; do
	tag="short copy wb drop c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	# runs into ENOSPC on purpose
	xfs_io -f -c "pwrite -q -S 0xab -b 1m 0 64m" "$M"/fill 2>/dev/null
	sync; rm -f "$M"/fill; sync
	if "$BIN" "$M"/f "$cs"; then echo "PASS: $tag data"; else fail "$tag data"; fi
	umount "$M"
	dmesg | grep -q "ntfs debug: short copy" ||
		echo "NOTE: $tag: no debug delay in this kernel"
	run_ntfsck $IMG "shortwb-c$cs"
done
dmesg_check
echo "### done"
