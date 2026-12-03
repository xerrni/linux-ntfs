# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a buffered write into a hole
# whose writer gets SIGKILL while the copy from user space is blocked
# (userfaultfd on the source buffer) must leave the rest of the cluster it
# stopped in reading as zeroes, and must not mark the volume as having
# errors (that forces VOLUME_IS_DIRTY at unmount). For each of $CLUSTERS:
# killed_short_write (C; built by make -C tests, or by hand with
# "cc -O2 -o killed_short_write killed_short_write.c"), then ntfsck -n and
# the "Failed to zero ... after a short write" error after unmount.
# KILLED_ARG=sync (set by killed_short_write_wb.sh) writes back the first
# page of the write before the kill, and KILLED_FILL=1 first fills the free
# space with 0xab and frees it, so every new cluster holds old data.
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/killed.img
BIN=$HARNESS/killed_short_write
[ -x "$BIN" ] || { fail "build $BIN on the host first"; exit 0; }
for cs in $CLUSTERS; do
	tag="killed short write${KILLED_ARG:+ $KILLED_ARG} c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	if [ -n "${KILLED_FILL:-}" ]; then	# runs into ENOSPC on purpose
		xfs_io -f -c "pwrite -q -S 0xab -b 1m 0 64m" "$M"/fill 2>/dev/null
		sync; rm -f "$M"/fill; sync
	fi
	# shellcheck disable=SC2086 # KILLED_ARG is one word or empty
	if "$BIN" "$M"/f "$cs" ${KILLED_ARG:-}; then echo "PASS: $tag data"; else fail "$tag data"; fi
	umount "$M"
	if dmesg | grep -q "after a short write"; then
		fail "$tag: volume marked with errors"
		dmesg -c | grep "after a short write" | head -2
	else
		echo "PASS: $tag no volume error"
	fi
	run_ntfsck $IMG "killed-c$cs"
done
dmesg_check
echo "### done"
