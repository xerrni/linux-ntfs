# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): what a compressed file has on
# disk past its end does not become file data.
#
# The last compression block of a file can hold old bytes past the end of the
# file, for example after a truncate. Write one block, set the data and the
# initialized size in the MFT record to its middle, read the file, append 10
# bytes and write 100 bytes into the fourth block. The range in between must
# read as zeroes, also after a remount. "cold" does not read the file first.
#
# Example:
#   CLUSTERS=4096 tests/run_guest_script.sh BUILD WORK tests/compressed_old_eof_data.sh
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/oldeof.img
cat > /mnt/oldeof.py <<'PY'
import os, random, struct, sys
what, path, cs = sys.argv[1], sys.argv[2], int(sys.argv[3])
random.seed(1)
cb = 16 * cs
size = cb // 2 + 100
FILL = {"text": (b"old data, gone " * cb)[:cb], "noise": random.randbytes(cb)}
names = [(k, r) for k in FILL for r in ("read", "cold")]
if what == "make":
    os.mkdir(f"{path}/c")
    for k, r in names:
        fd = os.open(f"{path}/c/{k}-{r}", os.O_RDWR | os.O_CREAT)
        os.setxattr(fd, "system.ntfs_attrib_be", b"\x00\x00\x08\x00")
        os.pwrite(fd, FILL[k], 0)
        os.fsync(fd)
        os.close(fd)
elif what == "damage":
    done = 0
    with open(path, "r+b") as f:
        img = f.read()
        pos = img.find(b"FILE")
        while pos >= 0:
            if pos % 512 == 0:
                at = pos + struct.unpack_from("<H", img, pos + 0x14)[0]
                while struct.unpack_from("<I", img, at)[0] < 0x80:
                    at += struct.unpack_from("<I", img, at + 4)[0]
                typ, _, nonres = struct.unpack_from("<IIB", img, at)
                if typ == 0x80 and nonres and struct.unpack_from("<Q", img, at + 0x38)[0] == cb \
                        and struct.unpack_from("<H", img, at + 12)[0] & 1:
                    f.seek(at + 0x30)
                    f.write(struct.pack("<QQ", size, size))
                    done += 1
            pos = img.find(b"FILE", pos + 1)
    print(f"{done} sizes changed")
    # $MFTMirr has none of these files
    if done != len(names):
        print("FAIL: could not change them all")
else:
    for k, r in names:
        fd = os.open(f"{path}/c/{k}-{r}", os.O_RDWR if what == "write" else os.O_RDONLY)
        if what == "write":
            if r == "read":
                assert len(os.pread(fd, cb, 0)) == size
            assert os.pwrite(fd, b"A" * 10, size) == 10
            assert os.pwrite(fd, b"N" * 100, 3 * cb) == 100
        want = FILL[k][:size] + b"A" * 10
        want += bytes(3 * cb - len(want)) + b"N" * 100
        got = os.pread(fd, len(want) + 1, 0)
        bad = [i for i in range(len(want)) if i >= len(got) or got[i] != want[i]]
        print(f"{'FAIL: ' if bad or len(got) != len(want) else ''}{what} {k}-{r}: {len(got)} bytes, "
              f"{len(bad)} wrong{f', first at {bad[0]}' if bad else ''}")
        os.close(fd)
PY
for cs in $CLUSTERS; do
	tag="compressed old eof data c$cs"
	mark "$tag"
	if [ "$cs" -gt 4096 ]; then
		echo "SKIP: $tag: no compression with clusters above 4096"
		continue
	fi
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	{
		mount -i -t ntfs -o loop $IMG "$M" && python3 /mnt/oldeof.py make "$M" "$cs"; umount "$M"
		python3 /mnt/oldeof.py damage $IMG "$cs"
		mount -i -t ntfs -o loop $IMG "$M" && python3 /mnt/oldeof.py write "$M" "$cs"; umount "$M"
		mount -i -t ntfs -o loop,ro $IMG "$M" && python3 /mnt/oldeof.py check "$M" "$cs"; umount "$M"
	} > /mnt/oldeof.out 2>&1
	cat /mnt/oldeof.out
	if grep -qE 'FAIL|Traceback' /mnt/oldeof.out || [ "$(grep -c '^check ' /mnt/oldeof.out)" != 4 ]; then
		fail "$tag"
	else
		echo "PASS: $tag"
	fi
	run_ntfsck $IMG "compressed-old-eof-c$cs"
done
rm -f $IMG
dmesg_check
echo "### done"
