# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): FALLOC_FL_COLLAPSE_RANGE over
# all clusters of a file whose mapping pairs need several MFT records.
#
# The attribute became resident, but its extent records stayed, with the old
# mapping pairs. Deleting the file then freed those clusters a second time,
# also when another file had got them meanwhile.
#
# For each of $CLUSTERS: fragment the free space, write f into it, collapse
# all of f and unmount; ntfsck -n must find nothing. Then the same without the
# unmount: g takes the free space, f is deleted, h takes what is free now, and
# g must still have its data.
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/collapse-frag.img
cat > /mnt/collapse_frag.py <<'PY'
import ctypes, errno, os, sys
step, mnt, cs = sys.argv[1], sys.argv[2], int(sys.argv[3])
libc = ctypes.CDLL(None, use_errno=True)
libc.fallocate.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_long, ctypes.c_long]
f = os.path.join(mnt, "f")
size = 2000 * cs

def fill(name, byte, limit=None):
    """Write NAME until the volume is full or it has LIMIT bytes."""
    fd, n = os.open(os.path.join(mnt, name), os.O_RDWR | os.O_CREAT), 0
    block = bytes([byte]) * max(cs, 4096)
    try:
        while limit is None or n < limit:
            n += os.write(fd, block)
            if n % (256 * len(block)) == 0:
                os.fsync(fd)
        os.fsync(fd)
    except OSError as e:
        if e.errno != errno.ENOSPC:
            raise
    os.close(fd)
    return n

if step == "collapse":
    size = fill("f", 0x46, size)
    os.sync()
    fd = os.open(f, os.O_RDWR)
    if libc.fallocate(fd, 8, 0, size):
        sys.exit(f"collapse range: {os.strerror(ctypes.get_errno())}")
    os.fsync(fd)
    left = os.fstat(fd).st_size
    os.close(fd)
    print(f"collapsed {size} bytes, {left} left")
    sys.exit(left != 0)

n = fill("g", 0x47)
os.sync()
os.unlink(f)
os.sync()
h = fill("h", 0x48)
os.sync()
with open("/proc/sys/vm/drop_caches", "w") as c:
    c.write("3")
n = os.path.getsize(os.path.join(mnt, "g"))
bad = 0
with open(os.path.join(mnt, "g"), "rb") as g:
    while b := g.read(1 << 20):
        bad += len(b) - b.count(0x47)
print(f"g has {n} bytes, h {h}, {bad} bytes of g are wrong")
sys.exit(bad != 0)
PY
for cs in $CLUSTERS; do
for step in unmount reuse; do
	tag="collapse whole fragmented file, $step c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s $((cs * 8192 < 33554432 ? 33554432 : cs * 8192)) $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	python3 "$HARNESS/make_fragmented.py" "$M" "$((cs > 1024 ? cs : 1024))"
	if python3 /mnt/collapse_frag.py collapse "$M" "$cs" &&
	   { [ $step = unmount ] || python3 /mnt/collapse_frag.py reuse "$M" "$cs"; }; then
		echo "PASS: $tag"
	else
		fail "$tag"
	fi
	umount "$M"
	run_ntfsck $IMG "collapse-frag-$step-c$cs"
done
done
rm -f $IMG
dmesg_check
echo "### done"
