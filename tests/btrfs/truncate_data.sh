#!/bin/bash
# truncate_data.sh: a shrinking truncate of a compressed inline extent that fails at
# the qgroup limit must leave the file as it was, in the test VM as root.
# C: the file is in the page cache. Its data must not read as zeroes after the
#    failure, nor after a later one-byte write and a drop of the cache.
# D: 4096 bytes and an extent preallocated at 8192 with KEEP_SIZE. The size
#    must stay 4096.
# E: a 3000-byte inline extent of a file with size 8192 (extended, committed,
#    and copied before the block was written again). The size must stay 8192.
#
#   truncate_data.sh SCRATCH_DIR
#
# Example:
#   truncate_data.sh /mnt/t6
set -u
case "${1:-}" in -h|--help|"") sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0;; esac
W=$1; mkdir -p "$W/mnt"; img=$W/a.img; mnt=$W/mnt
cat > "$W/t.py" <<'PY'
import ctypes, fcntl, os, subprocess, sys
mode, m = sys.argv[1], sys.argv[2]
N = 49
libc = ctypes.CDLL(None, use_errno=True)
libc.fallocate.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_longlong, ctypes.c_longlong]


def sh(*a):
    return subprocess.run(a, check=True, capture_output=True, text=True).stdout


def rfer():
    for l in sh("btrfs", "qgroup", "show", "--raw", m).split("\n"):
        if l.startswith("0/5"):
            return int(l.split()[1])


def make(f, size):
    fd = os.open(f, os.O_RDWR | os.O_CREAT, 0o644)
    os.write(fd, b"\xab" * size)
    os.fsync(fd)
    return fd


def shrink(fd, h):	# True if the truncate worked
    os.sync()
    sh("btrfs", "qgroup", "limit", str(rfer() + h * 4096), "0/5", m)
    try:
        os.ftruncate(fd, 1000)
        return True
    except OSError as e:
        return False
    finally:
        sh("btrfs", "qgroup", "limit", "none", "0/5", m)


if mode == "E0":	# files whose size grew, committed without the data
    for h in range(N):
        make(f"{m}/f{h}", 3000)
    os.sync()
    for h in range(N):
        os.truncate(f"{m}/f{h}", 8192)
    fd = os.open(m, os.O_RDONLY)
    b = fcntl.ioctl(fd, 0x80089418, b"\0" * 8)	# BTRFS_IOC_START_SYNC
    fcntl.ioctl(fd, 0x40089416, b)		# BTRFS_IOC_WAIT_SYNC
    sys.exit()

failed = bad = 0
fds = []
for h in range(N):
    f = f"{m}/{'f' if mode == 'E' else mode}{h}"
    size = {"C": 3000, "D": 4096, "E": 8192}[mode]
    if mode == "E":
        fd = os.open(f, os.O_RDWR)
        assert os.fstat(fd).st_size == size
    else:
        fd = make(f, size)
    data = 3000 if mode == "E" else size
    if mode == "D" and libc.fallocate(fd, 1, 8192, 4096):
        sys.exit("fallocate failed")
    want = b"\xab" * data + bytes(size - data)
    if os.pread(fd, 16384, 0) != want:
        sys.exit("wrong data before the truncate")
    if shrink(fd, h):
        want = want[:1000]
    else:
        failed += 1
    got = os.pread(fd, 16384, 0)
    if got != want:
        bad += 1
        print(f"BAD {mode} headroom {h * 4096}: size {len(want)} -> {len(got)},"
              f" {sum(a != b for a, b in zip(got, want))} bytes differ in the cache")
    os.pwrite(fd, b"\xab", 0)
    fds.append((h, fd, want))
os.sync()
open("/proc/sys/vm/drop_caches", "w").write("3")
for h, fd, want in fds:
    got = os.pread(fd, 16384, 0)
    if got != want:
        bad += 1
        print(f"BAD {mode} headroom {h * 4096}: size {len(got)}, wanted {len(want)},"
              f" {sum(a != b for a, b in zip(got, want))} bytes differ on disk")
print(f"RESULT {mode}: {failed} of {N} truncates failed, bad={bad}")
PY
start() { btrfs quota enable "$mnt"; btrfs quota rescan -w "$mnt" >/dev/null; }
for t in C D E; do
	echo "=== $t"
	rm -f "$W"/*.img; truncate -s 1G "$img"; mkfs.btrfs -q -f "$img"
	mount -o loop,compress=zlib,max_inline=2048,commit=300 "$img" "$mnt" || exit 1
	if [ $t = E ]; then
		python3 "$W/t.py" E0 "$mnt"; cp --sparse=always "$img" "$W/b.img"; umount "$mnt"
		mv "$W/b.img" "$img"
		mount -o loop,compress=zlib,max_inline=2048 "$img" "$mnt" || exit 1
	fi
	start; python3 "$W/t.py" $t "$mnt" || echo "BAD $t: the test itself failed"
	umount "$mnt"; btrfs check "$img" > "$W/check" 2>&1 || { echo "BAD btrfs check $t"; tail -5 "$W/check"; }
done
echo "=== end"
