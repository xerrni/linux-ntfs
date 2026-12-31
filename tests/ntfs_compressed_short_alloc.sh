# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): writes to a compressed file
# whose allocation ends inside a compression block.
#
# A compression block is 16 clusters.  fallocate(KEEP_SIZE) on an empty file
# allocates fewer, and the file can be made compressed after that.  A write
# that does not go past the allocated size does not extend it, but it replaces
# the runs of the whole block, also past the last allocated cluster.
# For each of $CLUSTERS up to 4096, 1, 8 and 15 allocated clusters, one more
# case with only the second cluster allocated (the block then starts with
# a hole, and reading it does not fail), and data that compresses and that
# does not: write, fsync(), write again, compare the data after a remount,
# unlink; then ntfsck -n and a dmesg check.  Refusing to make such a file
# compressed is fine.
#
# Example:
#   CLUSTERS=4096 tests/run_guest_script.sh BUILD WORK tests/ntfs_compressed_short_alloc.sh
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/short-alloc.img
for cs in $CLUSTERS; do
	tag="compressed short alloc c$cs"
	mark "$tag"
	if [ "$cs" -gt 4096 ]; then
		echo "SKIP: $tag: no compression with clusters above 4096"
		continue
	fi
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	cat > /mnt/short.py <<'PY'
import ctypes, errno, os, random, struct, sys
mnt, cs, phase = sys.argv[1], int(sys.argv[2]), sys.argv[3]
libc = ctypes.CDLL(None, use_errno=True)
libc.fallocate.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_longlong, ctypes.c_longlong]
cb = 16 * cs
random.seed(1)
noise = random.randbytes(2 * cb)
text = (b"compressible text " * (2 * cb // 18 + 1))[:2 * cb]


bad = refused = 0
for first, n in (0, 1), (0, 8), (0, 15), (1, 1):
    for kind, data in ("text", text), ("noise", noise), ("once", noise):
        if kind == "once" and not first:
            continue	# one write is enough only after a hole
        name = f"{first}+{n}-{kind}"
        path = os.path.join(mnt, name)
        if phase == "check":
            with open(path, "rb") as f:
                got = f.read()
            want = open(f"/mnt/want-{name}", "rb").read()
            if got != want:
                i = next((i for i, (a, b) in enumerate(zip(got, want)) if a != b), min(len(got), len(want)))
                print(f"FAIL: {name}: after the remount byte {i} differs ({len(got)} bytes, {len(want)} expected)")
                bad += 1
            continue
        fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o644)
        step = "setup"
        end = (first + n) * cs
        want = bytearray()
        try:
            if libc.fallocate(fd, 1, first * cs, n * cs):	# KEEP_SIZE
                raise OSError(ctypes.get_errno(), "fallocate failed")
            try:
                os.setxattr(fd, "system.ntfs_attrib", struct.pack("<I", 0x800))
            except OSError as e:
                if e.errno != errno.EOPNOTSUPP:
                    raise
                refused += 1	# fine: the file stays uncompressed
            for step, ofs, length in (("first write", 0, end), ("second write", cs // 2, end - cs // 2),
                                      ("next block", cb, cs)):
                if kind == "once" and step != "first write":
                    break
                if os.pwrite(fd, data[ofs:ofs + length], ofs) != length:
                    print(f"FAIL: {name}: {step} was short")
                    bad += 1
                want.extend(bytes(max(0, ofs + length - len(want))))
                want[ofs:ofs + length] = data[ofs:ofs + length]
                os.fsync(fd)
        except OSError as e:
            print(f"FAIL: {name}: {step}: {e.strerror}")
            bad += 1
        open(f"/mnt/want-{name}", "wb").write(want)
        os.close(fd)
if phase == "write":
    print(f"{refused} of 9 files could not be made compressed")
sys.exit(1 if bad else 0)
PY
	python3 /mnt/short.py "$M" "$cs" write; rc=$?
	umount "$M"
	run_ntfsck $IMG "short-alloc-c$cs"
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag remount"; continue; }
	python3 /mnt/short.py "$M" "$cs" check; rc2=$?
	rm -f "$M"/*-text "$M"/*-noise "$M"/*-once || rc2=1
	umount "$M"
	run_ntfsck $IMG "short-alloc-unlinked-c$cs"
	if [ $rc = 0 ] && [ $rc2 = 0 ]; then echo "PASS: $tag"; else fail "$tag"; fi
done
rm -f $IMG
dmesg_check
echo "### done"
