# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a direct write to an empty file
# checks for the compression flag before it takes the inode lock. When the flag
# is set in between, the write goes through the compressed path. It must still
# raise the size of the file (see compressed_flag_dio_race.py). Cluster sizes
# $COMP_CLUSTERS (default "512 4096"), $RACE_SECONDS (default 15) each, then
# ntfsck -n and a dmesg check.
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/comp-flag.img
for cs in ${COMP_CLUSTERS:-512 4096}; do
	tag="compressed flag dio race c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	if python3 "$HARNESS"/compressed_flag_dio_race.py "$M" "${RACE_SECONDS:-15}" > "$W"/cfdr.txt; then
		echo "PASS: $tag"
		grep -q ' 0 hits' "$W"/cfdr.txt && echo "NOTE: $tag: no round hit the race"
	else
		fail "$tag"
	fi
	cat "$W"/cfdr.txt
	umount "$M"
	run_ntfsck $IMG "comp-flag-c$cs"
done
rm -f $IMG
dmesg_check
echo "### done"
