# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a buffered write into a hole
# below initialized_size whose copy stops 512 bytes into a page (PROT_NONE
# source), with writeback and fadvise(DONTNEED) of the range before the
# write's ->iomap_end(): the rest of the cluster must read as zeroes, not
# as the old contents of the reused clusters. The "second" runs write two
# clusters and stop the copy in the second, so that writeback of the first
# page runs while the second is dirty but ->put_folio() has not recorded
# the copy yet. Needs the kernel debug patch
# patches/debug-short-copy-delay.diff, which holds ->put_folio() and
# ->iomap_end() for 3 s each after a short copy; without it the windows are
# too narrow to hit. For each cluster size and mode: short_copy_wb_drop (C,
# built by make -C tests), then ntfsck -n. The free space is filled with 0xab first, so that every new
# cluster holds old data.
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/shortwb.img
BIN=$HARNESS/short_copy_wb_drop
[ -x "$BIN" ] || { fail "build $BIN on the host first"; exit 0; }
for run in 512 2048 4096 16384 65536 512:second 2048:second 4096:second \
	16384:second 65536:second; do
	cs=${run%%:*}
	mode=${run#"$cs"}; mode=${mode#:}
	tag="short copy wb drop c$cs${mode:+ $mode}"
	mark "$tag"
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	# runs into ENOSPC on purpose
	xfs_io -f -c "pwrite -q -S 0xab -b 1m 0 64m" "$M"/fill 2>/dev/null
	sync; rm -f "$M"/fill; sync
	# shellcheck disable=SC2086 # mode is one word or empty
	if "$BIN" "$M"/f "$cs" $mode; then echo "PASS: $tag data"; else fail "$tag data"; fi
	umount "$M"
	dmesg | grep -q "ntfs debug: short copy" ||
		echo "NOTE: $tag: no debug delay in this kernel"
	run_ntfsck $IMG "shortwb-c$cs${mode:+-$mode}"
done
dmesg_check
echo "### done"
