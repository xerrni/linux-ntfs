# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): extending a compressed file on
# a volume mounted with disable_sparse loses no clusters.
#
# ntfs_non_resident_attr_expand() allocated clusters for the new range, but
# added them to the runlist only when the file was not compressed. They stayed
# allocated without an owner, and the mapping pairs ended before the
# allocated size.
#
# For each of $CLUSTERS that can be compressed: without and with the option,
# write a compressed file with one write() and with two. The data must read
# back after a remount, deleting the file must give all space back, and
# ntfsck -n must find nothing.
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/comp-nosparse.img
cat > /mnt/comp_nosparse.py <<'PY'
import os, sys
step, mnt, how = sys.argv[1:4]
f = os.path.join(mnt, "f")
head = b"some old text. " * 20000
tail = b"and some more. " * 70000
want = head + tail

def free():
    os.sync()
    v = os.statvfs(mnt)
    return v.f_bfree * v.f_frsize

if step == "write":
    fd = os.open(f, os.O_RDWR | os.O_CREAT)
    os.close(fd)
    before = free()
    fd = os.open(f, os.O_RDWR)
    os.setxattr(fd, "system.ntfs_attrib_be", b"\x00\x00\x08\x00")
    with open("/mnt/free", "w") as o:
        o.write(str(before))
    try:
        if how == "append":
            os.pwrite(fd, head, 0)
            os.fsync(fd)
            os.pwrite(fd, tail, len(head))
        else:
            os.pwrite(fd, want, 0)
        os.fsync(fd)
    except OSError as e:
        sys.exit(f"write: {e.strerror}")
    os.close(fd)
    sys.exit(0)

got = open(f, "rb").read()
print("content", "same" if got == want else f"differs, {len(got)} of {len(want)} bytes")
os.unlink(f)
lost = int(open("/mnt/free").read()) - free()
print(f"{lost} bytes of free space lost")
sys.exit(got != want or lost > 0)
PY
for cs in $CLUSTERS; do
[ "$cs" -le 4096 ] || continue
for opt in "" ,disable_sparse; do
for how in once append; do
	tag="compressed ${opt#,} $how c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 128M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	ok=1
	mount -i -t ntfs -o "loop$opt" $IMG "$M" || { fail "$tag mount"; continue; }
	python3 /mnt/comp_nosparse.py write "$M" $how || ok=0
	umount "$M"
	run_ntfsck $IMG "compressed${opt#,}-$how-c$cs"
	mount -i -t ntfs -o "loop$opt" $IMG "$M" || { fail "$tag remount"; continue; }
	python3 /mnt/comp_nosparse.py check "$M" $how || ok=0
	umount "$M"
	if [ $ok = 1 ]; then echo "PASS: $tag"; else fail "$tag"; fi
done
done
done
rm -f $IMG
dmesg_check
echo "### done"
