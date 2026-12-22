# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a direct write that is not
# aligned to the logical block size must fail with EINVAL and leave the file as
# it was, whether it meets allocated clusters, a hole or the end of the
# file.  So must one with a second buffer that is not aligned, and one with
# RWF_NOWAIT.  An aligned write with RWF_NOWAIT into a hole must fail with
# EAGAIN and leave the times alone.  An aligned one without it must store its
# data.  A file that is still in its MFT record may take an unaligned one, but
# not fail with a part of it written.  For each of
# $CLUSTERS: a fresh 64 MiB volume, ntfsck -n; a dmesg check at the end.
#
# Example:
#   CLUSTERS=4096 tests/run_guest_script.sh BUILD WORK tests/dio_unaligned_hole.sh
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/dio-unaligned.img
cat > /mnt/dio_unaligned.py <<'PY'
import errno, mmap, os, sys, time
path, MIB = sys.argv[1], 1 << 20
buf = mmap.mmap(-1, MIB)
buf.write(b"\xaa" * MIB)
bad = 0


def write(name, off, length, want, flags=0, bufs=None):
    """One direct write; want is 0 or an errno, or None if both are fine."""
    global bad
    before = open(path, "rb").read()
    mtime = os.stat(path).st_mtime_ns
    time.sleep(0.02)
    fd = os.open(path, os.O_RDWR | os.O_DIRECT)
    err = 0
    try:
        n = os.pwritev(fd, bufs or [memoryview(buf)[:length]], off, flags)
        if n != length:
            err = -n
    except OSError as e:
        err = e.errno
    os.close(fd)
    if want is None:
        want = 0 if not err else errno.EINVAL
    after = open(path, "rb").read()
    expect = before
    if not want:
        expect = before.ljust(off + length, b"\0")
        expect = expect[:off] + b"\xaa" * length + expect[off + length:]
    touched = want and os.stat(path).st_mtime_ns != mtime
    ok = err == want and after == expect and not touched
    bad += not ok
    print(f"{'ok' if ok else 'BAD'}: {name}: got {errno.errorcode.get(err, err)}, "
          f"want {errno.errorcode.get(want, want)}, contents {'right' if after == expect else 'WRONG'}{', mtime changed' if touched else ''}")


with open(path, "wb") as f:             # 1 MiB of data, then a 3 MiB hole
    f.write(b"\x55" * MIB)
    f.truncate(4 * MIB)
    os.fsync(f.fileno())
for where, off in ("allocated", 0), ("hole", 2 * MIB), ("end of file", 4 * MIB):
    write(f"{where}, offset not aligned", off + 100, 4096, errno.EINVAL)
    write(f"{where}, length not aligned", off, 4196, errno.EINVAL)
    write(f"{where}, offset not aligned, NOWAIT", off + 100, 4096, errno.EINVAL, os.RWF_NOWAIT)
    two = [memoryview(buf)[:4096], memoryview(buf)[4196:8292]]
    write(f"{where}, second buffer not aligned", off, 8192, errno.EINVAL, bufs=two)
write("hole, aligned, NOWAIT", 3 * MIB, 65536, errno.EAGAIN, os.RWF_NOWAIT)
write("half allocated, aligned, NOWAIT", MIB - 65536, 131072, errno.EAGAIN, os.RWF_NOWAIT)
write("allocated, aligned", 0, 65536, 0)
write("hole, aligned", 2 * MIB, 65536, 0)
write("end of file, aligned", 4 * MIB, 65536, 0)
with open(path, "wb") as f:             # a file in its MFT record
    f.write(b"\x55" * 100)
    os.fsync(f.fileno())
for off, length in (0, 5000), (100, 4096), (0, 4096):
    write(f"resident file, {length} bytes at {off}", off, length, None)
    with open(path, "wb") as f:
        f.write(b"\x55" * 100)
        os.fsync(f.fileno())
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
