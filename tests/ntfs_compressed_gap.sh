# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): sizes of compressed files.
#
# 1. gap: a write past the initialized size of a compressed file raises that
#    size, and the range before the write has to read as zeroes, whatever its
#    clusters hold. Windows leaves such files: it truncates and extends a file
#    without writing its blocks. Write a file of four compression blocks, set
#    its initialized size in the MFT record to the middle of the first block,
#    and write 100 bytes into the first, third or fourth block (or far past the
#    end). Compare the file, also after a remount.
# 2. resident: ntfs-3g makes a 100 byte file in a compressed directory, and this
#    driver appends to it. The allocated size has to be one compression block;
#    it was 4 GiB.
#
# Example:
#   CLUSTERS=4096 tests/run_guest_script.sh BUILD WORK tests/ntfs_compressed_gap.sh
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/gap.img
cat > /mnt/gap.py <<'PY'
import os, random, struct, sys
what, path, cs = sys.argv[1], sys.argv[2], int(sys.argv[3])
random.seed(1)
cb = 16 * cs
init = cb // 2 + 100
# text compresses, noise does not
FILL = {"text": (b"old data, gone " * (4 * cb // 15 + 1))[:4 * cb], "noise": random.randbytes(4 * cb)}
AT = {"same": init + 300, "third": 2 * cb + 700, "fourth": 3 * cb, "far": 6 * cb + 10}
names = [(k, a) for k in FILL for a in AT]
if what == "make":
    os.mkdir(f"{path}/c")
    for k, a in names:
        fd = os.open(f"{path}/c/{k}-{a}", os.O_RDWR | os.O_CREAT)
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
                if typ == 0x80 and nonres and struct.unpack_from("<Q", img, at + 0x38)[0] == 4 * cb \
                        and struct.unpack_from("<H", img, at + 12)[0] & 1:
                    f.seek(at + 0x38)
                    f.write(struct.pack("<Q", init))
                    done += 1
            pos = img.find(b"FILE", pos + 1)
    print(f"{done} initialized sizes changed")
    # $MFTMirr has none of these files
    if done != len(names):
        print("FAIL: could not change them all")
elif what in ("write", "check"):
    for k, a in names:
        fd = os.open(f"{path}/c/{k}-{a}", os.O_RDWR if what == "write" else os.O_RDONLY)
        if what == "write":
            assert os.pwrite(fd, b"N" * 100, AT[a]) == 100
        want = bytearray(max(4 * cb, AT[a] + 100))
        want[:init] = FILL[k][:init]
        want[AT[a]:AT[a] + 100] = b"N" * 100
        got = os.pread(fd, len(want) + 1, 0)
        bad = [i for i in range(len(want)) if i >= len(got) or got[i] != want[i]]
        print(f"{'FAIL: ' if bad or len(got) != len(want) else ''}{what} {k}-{a}: {len(got)} bytes, "
              f"{len(bad)} wrong{f', first at {bad[0]}' if bad else ''}")
        os.close(fd)
PY
for cs in $CLUSTERS; do
	tag="compressed gap c$cs"
	mark "$tag"
	if [ "$cs" -gt 4096 ]; then
		echo "SKIP: $tag: no compression with clusters above 4096"
		continue
	fi
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	{
		mount -i -t ntfs -o loop $IMG "$M" && python3 /mnt/gap.py make "$M" "$cs"; umount "$M"
		python3 /mnt/gap.py damage $IMG "$cs"
		mount -i -t ntfs -o loop $IMG "$M" && python3 /mnt/gap.py write "$M" "$cs"; umount "$M"
		mount -i -t ntfs -o loop,ro $IMG "$M" && python3 /mnt/gap.py check "$M" "$cs"; umount "$M"
	} > /mnt/gap.out 2>&1
	cat /mnt/gap.out
	if grep -qE 'FAIL|Traceback' /mnt/gap.out || [ "$(grep -c '^check ' /mnt/gap.out)" != 8 ]; then
		fail "$tag"
	else
		echo "PASS: $tag"
	fi
	run_ntfsck $IMG "compressed-gap-c$cs"

	tag="compressed resident c$cs"
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1
	if ! mount_drv ntfs-3g "$IMG" rw; then fail "$tag ntfs-3g mount"; continue; fi
	mkdir "$M/c"; setfattr -h -v 0x00000810 -n system.ntfs_attrib_be "$M/c"
	head -c 100 /dev/zero > "$M/c/f"
	umount "$M"
	if ! mount_drv ntfs "$IMG" rw; then fail "$tag mount"; continue; fi
	head -c 1500 /dev/urandom >> "$M/c/f"
	umount "$M"
	size=$("$NTFSINFO" -F /c/f $IMG 2>/dev/null | awk '/attribute \$DATA/ {d = 1} d && /Allocated size/ {print $3; exit}')
	echo "$tag: allocated size $size"
	if [ "$size" = $((16 * cs)) ]; then echo "PASS: $tag"; else fail "$tag: allocated size $size"; fi
done
rm -f $IMG
dmesg_check
echo "### done"
