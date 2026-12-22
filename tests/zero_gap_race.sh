# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): the zeroing of the gap before a
# write past the end of a file must not touch the bytes before the old end when
# writeback allocates their cluster meanwhile (zero_gap_race, C, built by make
# -C tests).  $GAP_SECONDS (default 8) for each of $CLUSTERS with a low
# vm.dirty_bytes, then ntfsck -n and a dmesg check.
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/gap.img
BIN=$HARNESS/zero_gap_race
[ -x "$BIN" ] || { fail "build $BIN on the host first"; exit 0; }
sysctl -q -w vm.dirty_bytes=8192 vm.dirty_background_bytes=4096
for cs in $CLUSTERS; do
	tag="zero gap race c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	if "$BIN" "$M/f" "${GAP_SECONDS:-8}"; then echo "PASS: $tag"; else fail "$tag"; fi
	umount "$M"
	run_ntfsck $IMG "zero-gap-c$cs"
done
rm -f $IMG
dmesg_check
echo "### done"
