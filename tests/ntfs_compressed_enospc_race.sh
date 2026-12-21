# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): compressed writes that compete
# for the last free clusters. As many of them must succeed as fit.
# Run it with SMP=6 or more: the writers wait for each other by spinning.
#
# ntfs_cb_cluster_alloc() takes the clusters of a compression block run by
# run. When it did not reserve the whole block first, several writers could
# each take a part of what was left, and then all fail with ENOSPC although
# there was room for one or more of them.
# For each of $CLUSTERS up to 4096: fill a volume and punch single 2-cluster
# holes into the filler, so that every block needs eight runs and
# FREE = 40 clusters are free. Then four processes at a time write one block
# of 16 clusters that does not compress, each to its own sparse compressed
# file. Two of them fit. $ROUNDS times (default 300) the script counts the
# writes that worked, checks that the others got ENOSPC, reads the blocks
# back and drops them again. Then ntfsck -n and a dmesg check.
#
# Example:
#   SMP=6 CLUSTERS=4096 tests/run_guest_script.sh BUILD WORK tests/ntfs_compressed_enospc_race.sh
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/enospc-race.img
cat > /mnt/enospc_race.py <<'PY'
import ctypes, errno, mmap, os, random, struct, sys
path, cs, rounds = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
WRITERS, NEED, FREE = 4, 16, 40
libc = ctypes.CDLL(None, use_errno=True)
def punch(fd, off, n):
    if libc.fallocate(fd, 3, ctypes.c_long(off), ctypes.c_long(n)):
        raise OSError(ctypes.get_errno(), "punch")
def drop(fd):                       # a block of zeroes is stored as a hole
    if os.pwrite(fd, bytes(cb), 0) != cb:
        raise OSError("short write of zeroes")
def free():
    os.sync()
    return os.statvfs(path).f_bfree
cb = NEED * cs
random.seed(1)
data = [random.randbytes(cb) for _ in range(WRITERS)]
os.mkdir(f"{path}/c")
fds = []
for i in range(WRITERS):
    fd = os.open(f"{path}/c/w{i}", os.O_RDWR | os.O_CREAT)
    os.setxattr(fd, "system.ntfs_attrib", struct.pack("<I", 0x800))
    os.pwrite(fd, data[i], 0)       # the MFT record and its runs exist
    os.fsync(fd)
    drop(fd)
    fds.append(fd)
fill = os.open(f"{path}/fill", os.O_RDWR | os.O_CREAT)
size, step = 0, 1 << 22
while step >= cs:
    try:
        os.posix_fallocate(fill, size, step)
        size += step
    except OSError as e:
        if e.errno != errno.ENOSPC:
            raise
        os.ftruncate(fill, size)
        step //= 2
os.fsync(fill)
i = 0
while free() < FREE and i < 200:
    punch(fill, (64 + 8 * i) * cs, 2 * cs)
    i += 1
start = free()
fit = start // NEED
print(f"free {start} clusters in 2-cluster holes, {fit} of {WRITERS} writers fit")
if not 0 < fit < WRITERS:
    sys.exit("setup: wrong number of free clusters")
bad = other = 0
ready = mmap.mmap(-1, 4096)
for r in range(rounds):
    ready[:WRITERS + 1] = bytes(WRITERS + 1)
    pids = []
    for i in range(WRITERS):
        pid = os.fork()
        if not pid:
            ready[i] = 1
            while not ready[WRITERS]:   # spin: all start within microseconds
                pass
            try:
                os._exit(0 if os.pwrite(fds[i], data[i], 0) == cb else 3)
            except OSError as e:
                os._exit(1 if e.errno == errno.ENOSPC else 2)
        pids.append(pid)
    while sum(ready[:WRITERS]) != WRITERS:
        pass
    ready[WRITERS] = 1
    rc = [os.waitstatus_to_exitcode(os.waitpid(p, 0)[1]) for p in pids]
    if any(c > 1 for c in rc):
        other += 1
    if rc.count(0) != fit:
        bad += 1
    # Read from the disk. drop_caches, because compressed reads can find the
    # former contents of reused clusters in the block device's page cache.
    with open("/proc/sys/vm/drop_caches", "w") as f:
        f.write("1")
    for i in range(WRITERS):
        if rc[i] == 0:
            if os.pread(fds[i], cb, 0) != data[i]:
                print(f"FAIL: round {r}: writer {i} reads back wrong data")
                other += 1
        drop(fds[i])
end = free()
print(f"{bad} of {rounds} rounds with fewer or more than {fit} writes, {other} with other errors, free {start} -> {end}")
sys.exit(1 if bad or other or end != start else 0)
PY
for cs in $CLUSTERS; do
	tag="compressed enospc race c$cs"
	mark "$tag"
	if [ "$cs" -gt 4096 ]; then
		echo "SKIP: $tag: no compression with clusters above 4096"
		continue
	fi
	rm -f $IMG; truncate -s 32M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	if python3 /mnt/enospc_race.py "$M" "$cs" "${ROUNDS:-300}"; then echo "PASS: $tag"; else fail "$tag"; fi
	umount "$M"
	run_ntfsck $IMG "enospc-race-c$cs"
done
rm -f $IMG
dmesg_check
echo "### done"
