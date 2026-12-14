# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a fallocate() that fails must
# not leave clusters in the file that nobody zeroed.
#
# ntfs_attr_fallocate() put the clusters of a hole below initialized_size
# into the runlist and zeroed them on disk only then. When the zeroing
# failed, the clusters stayed mapped and reads returned what they held
# before, data of deleted files.
#
# For each of $CLUSTERS: the free space is filled with 0x5a and freed again,
# the file is 1 MiB with data in its first and last 64 KiB and a hole in
# between. The volume is on a dm device that fails every write while
# fallocate() of the hole runs. fallocate() must fail, and the hole must then
# read as zeroes with the page cache dropped, and again after a remount. A
# second fallocate() with working writes must succeed, and the range must
# still read as zeroes.
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/falloc-zero.img


scan() {	# scan LOOPDEV SECTORS
	python3 - "$1" "$2" "$M" <<'PY'
import ctypes, errno, os, subprocess, sys
loop, sectors, m = sys.argv[1], int(sys.argv[2]), sys.argv[3]
p = os.path.join(m, "F")
libc = ctypes.CDLL(None, use_errno=True)
libc.fallocate.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_longlong,
                           ctypes.c_longlong]
SIZE, EDGE = 1 << 20, 64 << 10
OK = "0 %d linear %s 0" % (sectors, loop)
BAD = "0 %d flakey %s 0 0 60 1 error_writes" % (sectors, loop)

def run(*cmd):
    subprocess.run(cmd, check=True)

def table(t):
    # no filesystem freeze or flush: only this fallocate() may see it
    run("dmsetup", "suspend", "--nolockfs", "--noflush", "fz")
    run("dmsetup", "reload", "fz", "--table", t)
    run("dmsetup", "resume", "--noudevsync", "fz")

def remount():
    run("umount", m)
    run("mount", "-i", "-t", "ntfs", "/dev/mapper/fz", m)

def stale(what):
    with open("/proc/sys/vm/drop_caches", "w") as f:
        f.write("3")
    with open(p, "rb") as f:
        data = f.read()
    assert len(data) == SIZE
    n = SIZE - 2 * EDGE - data[EDGE:-EDGE].count(0)
    print("%s %s: %d bytes of old data" % ("BAD" if n else "ok", what, n))
    return n != 0

# old contents for every free cluster
junk = os.path.join(m, "junk")
with open(junk, "wb", buffering=0) as f:
    try:
        while True:
            f.write(b"\x5a" * (1 << 20))
    except OSError as e:
        assert e.errno == errno.ENOSPC
    os.fsync(f.fileno())
os.unlink(junk)
remount()

fd = os.open(p, os.O_RDWR | os.O_CREAT, 0o644)
os.ftruncate(fd, SIZE)
os.pwrite(fd, b"\x11" * EDGE, 0)
os.pwrite(fd, b"\x11" * EDGE, SIZE - EDGE)
# KEEP_SIZE | PUNCH_HOLE, whatever the driver allocated in between
if libc.fallocate(fd, 3, EDGE, SIZE - 2 * EDGE):
    raise OSError(ctypes.get_errno(), "punch hole")
os.fsync(fd)
os.sync()
table(BAD)
r = libc.fallocate(fd, 0, EDGE, SIZE - 2 * EDGE)
err = ctypes.get_errno() if r else 0
table(OK)
print("fallocate with failing writes: %d, errno %d" % (r, err))
bad = stale("after the failed fallocate")
os.close(fd)
remount()
bad |= stale("after a remount")
fd = os.open(p, os.O_RDWR)
if libc.fallocate(fd, 0, EDGE, SIZE - 2 * EDGE):
    raise OSError(ctypes.get_errno(), "second fallocate")
os.fsync(fd)
bad |= stale("after a second fallocate")
os.close(fd)
sys.exit(2 if not r else 1 if bad else 0)
PY
}

for cs in $CLUSTERS; do
	tag="falloc zero c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 24M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	loop=$(losetup -f --show $IMG)
	sectors=$(blockdev --getsz "$loop")
	if ! dmsetup create --noudevsync fz --table "0 $sectors linear $loop 0" ||
	   ! dmsetup mknodes fz; then
		fail "$tag dmsetup"
		losetup -d "$loop"
		continue
	fi
	if mount -i -t ntfs /dev/mapper/fz "$M"; then
		scan "$loop" "$sectors"
		case $? in
		0) echo "PASS: $tag";;
		2) fail "$tag: fallocate did not fail";;
		*) fail "$tag: old data in the file";;
		esac
		umount "$M"
	else
		fail "$tag mount"
	fi
	dmsetup remove --noudevsync fz
	losetup -d "$loop"
	run_ntfsck $IMG "falloc-zero-c$cs"
done
rm -f $IMG
dmesg_check
echo "### done"
