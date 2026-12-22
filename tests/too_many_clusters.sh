# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a volume whose boot sector says
# that it has 2^32 clusters or more must not mount. Counters of clusters in the
# driver have 32 bits.
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/many.img
for cs in $CLUSTERS; do
	tag="too many clusters c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount_drv ntfs $IMG || { fail "$tag mount before"; continue; }
	umount "$M"
	for n in $((1 << 32)) $(((1 << 32) + 1)) $((1 << 40)); do
		python3 -c 'import struct, sys
for at in 0, 64 * 2 ** 20 - 512:        # the copy at the end, too
    with open(sys.argv[1], "r+b") as f:
        f.seek(at + 0x28)
        f.write(struct.pack("<Q", int(sys.argv[2])))' $IMG $((n * cs / 512))
		if mount_drv ntfs $IMG 2> /dev/null; then
			umount "$M"; fail "$tag: mounted with $n"
		else
			echo "PASS: $tag: $n refused"
		fi
	done
done
dmesg | grep -c 'Cannot handle 64-bit clusters' | sed 's/^/refused for the count of clusters: /'
rm -f $IMG
dmesg_check
echo "### done"
