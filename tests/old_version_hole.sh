# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): holes on a volume of NTFS 1.2.
#
# Before NTFS 3.0 a hole is stored with LCN -1, later without an LCN.  The
# driver writes its own number for a hole, -2, and then refuses to read it.
# Make a sparse file, set the version of the volume to 1.2 in $Volume, write
# into the hole so that the mapping pairs are built again, and read the file
# after a new mount.  For each of $CLUSTERS.  No ntfsck: it expects 3.x.
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/oldver.img
cat > /mnt/oldver.py <<'PY'
"""Set the version in $VOLUME_INFORMATION of MFT record 3 and its mirror."""
import struct, sys
with open(sys.argv[1], "r+b") as f:
    boot = f.read(512)
    cluster = struct.unpack_from("<H", boot, 11)[0] * boot[13]
    size = struct.unpack_from("<b", boot, 64)[0]
    size = size * cluster if size > 0 else 1 << -size
    for lcn in struct.unpack_from("<QQ", boot, 48):
        pos = lcn * cluster + 3 * size
        f.seek(pos)
        rec = f.read(size)
        assert rec[:4] == b"FILE"
        a = struct.unpack_from("<H", rec, 20)[0]
        while struct.unpack_from("<I", rec, a)[0] != 0x70:
            a += struct.unpack_from("<I", rec, a + 4)[0]
        ver = a + struct.unpack_from("<H", rec, a + 20)[0] + 8
        print(f"version {rec[ver]}.{rec[ver + 1]} -> 1.2")
        f.seek(pos + ver)
        f.write(b"\1\2")
PY
for cs in $CLUSTERS; do
	tag="old version hole c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount_drv ntfs $IMG || { fail "$tag mount"; continue; }
	truncate -s 4M "$M/f"
	umount "$M"
	python3 /mnt/oldver.py $IMG || { fail "$tag set version"; continue; }
	mount_drv ntfs $IMG || { fail "$tag mount 1.2"; continue; }
	dmesg | grep -i 'volume version' | tail -1
	yes data | dd of="$M/f" bs=64K count=1 seek=16 iflag=fullblock conv=notrunc,fsync status=none ||
		fail "$tag write"
	umount "$M"
	mount_drv ntfs $IMG || { fail "$tag mount again"; continue; }
	{ head -c 1M /dev/zero; yes data | head -c 64K; head -c $((3 * 1048576 - 65536)) /dev/zero; } > /mnt/oldver.want
	if cmp "$M/f" /mnt/oldver.want; then echo "PASS: $tag"; else fail "$tag"; fi
	umount "$M"
done
rm -f $IMG /mnt/oldver.want
dmesg_check
echo "### done"
