# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a compressed write must hold
# mrec_lock while it changes the mapping pairs. It can replace the attribute
# list, which lookups in other processes walk under mrec_lock only (see
# ntfs_compressed_xattr_race.py). 512-byte clusters, free space in 2-cluster
# holes, RACE_SECONDS (default 30) of writes; then the contents, ntfsck -n and
# a dmesg check (KASAN, lockdep).
# The read checks need the fix "ntfs: allocate and write a compression block
# run by run": without it the writes overwrite other files.
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/comp-xattr.img
rm -f $IMG; truncate -s 64M $IMG
mkntfs -F -Q -q -c 512 $IMG >/dev/null 2>&1 || { fail "mkntfs"; exit; }
mount -i -t ntfs -o loop $IMG "$M" || { fail "mount"; exit; }
python3 "$HARNESS"/make_fragmented.py "$M" 1024
: > "$M"/c.bin
setfattr -h -v 0x00000800 -n system.ntfs_attrib_be "$M"/c.bin || fail "set compressed"
if python3 "$HARNESS"/ntfs_compressed_xattr_race.py "$M"/c.bin "${RACE_KB:-4096}" "${RACE_SECONDS:-30}"; then
	echo "PASS: contents"
else
	fail "contents differ or the writer failed"
fi
umount "$M"
run_ntfsck $IMG comp-xattr
rm -f $IMG
dmesg_check
echo "### done"
