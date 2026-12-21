# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a direct write that is not
# aligned to the logical block size must fail with EINVAL and leave the file as
# it was, whether it meets allocated clusters, a hole or the end of the
# file.  An aligned one into a hole must store its data.  For each of
# $CLUSTERS: a fresh 64 MiB volume, ntfsck -n; a dmesg check at the end.
#
# Example:
#   CLUSTERS=4096 tests/run_guest_script.sh BUILD WORK tests/dio_unaligned_hole.sh
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/dio-unaligned.img
cat > /mnt/dio_unaligned.py <<'PY'
import errno, mmap, os, sys
path, MIB = sys.argv[1], 1 << 20
buf = mmap.mmap(-1, MIB)
buf.write(b"\xaa" * MIB)
bad = 0


def write(name, off, length, want):
    """One direct write; want is 0 or an errno."""
    global bad
    before = open(path, "rb").read()
    fd = os.open(path, os.O_RDWR | os.O_DIRECT)
    err = 0
    try:
        n = os.pwritev(fd, [memoryview(buf)[:length]], off)
        if n != length:
            err = -n
    except OSError as e:
        err = e.errno
    os.close(fd)
    after = open(path, "rb").read()
    expect = before
    if not want:
        expect = before.ljust(off + length, b"\0")
        expect = expect[:off] + b"\xaa" * length + expect[off + length:]
    ok = err == want and after == expect
    bad += not ok
    print(f"{'ok' if ok else 'BAD'}: {name}: got {errno.errorcode.get(err, err)}, "
          f"want {errno.errorcode.get(want, want)}, contents {'right' if after == expect else 'WRONG'}")


with open(path, "wb") as f:             # 1 MiB of data, then a 3 MiB hole
    f.write(b"\x55" * MIB)
    f.truncate(4 * MIB)
    os.fsync(f.fileno())
for where, off in ("allocated", 0), ("hole", 2 * MIB), ("end of file", 4 * MIB):
    write(f"{where}, offset not aligned", off + 100, 4096, errno.EINVAL)
    write(f"{where}, length not aligned", off, 4196, errno.EINVAL)
write("allocated, aligned", 0, 65536, 0)
write("hole, aligned", 2 * MIB, 65536, 0)
write("end of file, aligned", 4 * MIB, 65536, 0)
print(f"checked: {bad} bad")
sys.exit(bad > 0)
PY
for cs in $CLUSTERS; do
	tag="dio unaligned hole c$cs"
	mark "$tag"
	rm -f "$IMG"; truncate -s 64M "$IMG"
	mkntfs -F -Q -q -c "$cs" "$IMG" >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop "$IMG" "$M" || { fail "$tag mount"; continue; }
	out=$(python3 /mnt/dio_unaligned.py "$M/f" 2>&1); rc=$?
	echo "$out"
	if [ $rc = 0 ] && grep -q '^checked: 0 bad' <<< "$out"; then echo "PASS: $tag"; else fail "$tag"; fi
	umount "$M"
	run_ntfsck "$IMG" "dio-unaligned-hole-c$cs"
done
rm -f "$IMG"
dmesg_check
echo "### done"
