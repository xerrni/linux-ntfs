# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): parallel buffered writes into
# holes of different files on a nearly full volume must not reserve more
# clusters than are free (see delalloc_reserve_race.py). One fresh volume per
# cluster size of $CLUSTERS, RACE_SECONDS (default 15) of rounds each, then
# ntfsck -n and a dmesg check. RACE_WRITERS (default 8) writer processes.
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/reserve-race.img
for cs in $CLUSTERS; do
	tag="reserve race c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	if python3 "$HARNESS"/delalloc_reserve_race.py "$M" "$cs" "${RACE_SECONDS:-15}" "${RACE_WRITERS:-8}"; then
		echo "PASS: $tag"
	else
		fail "$tag: overcommitted"
	fi
	umount "$M"
	run_ntfsck $IMG "reserve-race-c$cs"
done
rm -f $IMG
dmesg_check
echo "### done"
