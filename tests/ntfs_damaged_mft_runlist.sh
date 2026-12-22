# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a volume whose $MFT cannot be
# mapped completely does not mount.
#
# When the mapping pairs of $MFT end after one cluster although its allocated
# size covers more, and its highest VCN is 0, which is also right for an extent
# of one cluster, the rest of $MFT stayed unmapped without an error. Damage
# record 0 like that on a volume with 16 KiB clusters, so that the first cluster
# holds the system files, and mount it: that has to fail. The undamaged volume
# has to mount.
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/mftrl.img
tag="damaged MFT runlist"
mark "$tag"
rm -f $IMG; truncate -s 64M $IMG
mkntfs -F -Q -q -c 16384 $IMG >/dev/null 2>&1 || fail "$tag mkntfs"
if mount -i -t ntfs -o loop $IMG "$M"; then
	# more records than fit in one cluster
	for i in $(seq 100); do : > "$M/f$i"; done
	umount "$M"
	echo "PASS: $tag: the undamaged volume mounts"
else
	fail "$tag: the undamaged volume does not mount"
fi
if ! python3 - $IMG <<'PY'
import struct, sys
with open(sys.argv[1], "r+b") as f:
    boot = f.read(512)
    lcn = struct.unpack_from("<Q", boot, 0x30)[0]
    at = lcn * 16384
    f.seek(at)
    rec = f.read(1024)
    a = struct.unpack_from("<H", rec, 20)[0]
    while struct.unpack_from("<I", rec, a)[0] != 0x80:
        a += struct.unpack_from("<I", rec, a + 4)[0]
    mp = a + struct.unpack_from("<H", rec, a + 32)[0]
    high, alloc = struct.unpack_from("<Q", rec, a + 24)[0], struct.unpack_from("<Q", rec, a + 40)[0]
    n = rec[mp] & 15
    after = mp + 1 + n + (rec[mp] >> 4)
    print(f"$MFT: highest VCN {high}, {alloc // 16384} clusters, mapping pairs {rec[mp:mp + 8].hex()}")
    if high < 1:
        sys.exit("FAIL: $MFT has one cluster only")
    f.seek(at + a + 24)
    f.write(bytes(8))
    f.seek(at + mp + 1)
    f.write((1).to_bytes(n, "little"))
    f.seek(at + after)
    f.write(b"\0")
PY
then
	fail "$tag: could not damage it"
elif mount -i -t ntfs -o loop,ro $IMG "$M"; then
	umount "$M"
	fail "$tag: the damaged volume mounts"
else
	echo "PASS: $tag: the damaged volume does not mount"
fi
rm -f $IMG
dmesg_check
echo "### done"
