# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): writes to a compressed file
# past 2 GiB.
#
# ntfs_compress_write() kept the start of the compression block in an int, so
# past 2 GiB it looked up the wrong pages: a write that covers only part of a
# block compressed zeroes in place of the rest of it.
#
# For each of $COMP_CLUSTERS (default "512 4096") and each of a few offsets
# around 2 and 4 GiB: write 64 KiB of text, fsync, drop the page cache,
# overwrite 100 bytes in it, and read all of it back, from the page cache and
# from disk.
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/comp2g.img
for cs in ${COMP_CLUSTERS:-512 4096}; do
	tag="compressed past 2 GiB c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	if python3 - "$M" <<'PY'
import os, sys
m, bad = sys.argv[1], 0
G = 1 << 30
LEN = 64 << 10

def drop():
    with open("/proc/sys/vm/drop_caches", "w") as f:
        f.write("3")

for k, off in enumerate((G, 2 * G - LEN, 2 * G, 3 * G, 4 * G, 5 * G + LEN)):
    p = os.path.join(m, "F%d" % k)
    fd = os.open(p, os.O_RDWR | os.O_CREAT, 0o644)
    os.setxattr(p, "system.ntfs_attrib_be", b"\x00\x00\x08\x00")
    data = bytearray((b"line of text %d\n" % k * LEN)[:LEN])
    assert os.pwrite(fd, data, off) == LEN
    os.fsync(fd)
    drop()
    data[1000:1100] = b"x" * 100
    assert os.pwrite(fd, b"x" * 100, off + 1000) == 100
    for what in ("cached", "from disk"):
        got = os.pread(fd, LEN, off)
        if got != data:
            bad += 1
            print("BAD offset %#x: %d bytes differ %s"
                  % (off, sum(a != b for a, b in zip(got, data)), what))
        os.fsync(fd)
        drop()
    os.close(fd)
sys.exit(1 if bad else 0)
PY
	then
		echo "PASS: $tag"
	else
		fail "$tag"
	fi
	umount "$M"
	run_ntfsck $IMG "comp2g-c$cs"
done
rm -f $IMG
dmesg_check
echo "### done"
