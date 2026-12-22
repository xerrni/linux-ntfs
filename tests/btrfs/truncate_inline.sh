#!/bin/bash
# truncate_inline.sh: shrink 3000-byte compressed inline files to 1000 bytes at
# the qgroup limit, in the test VM as root. Such an extent cannot be cut in
# place, and writing it again can fail at the limit. The truncate must work
# anyway, and nobody may see the old bytes past the new size:
#   I   the file is on disk; afterwards the cache is dropped, and the last page
#       is read through mmap;
#   J   the file has dirty data that another thread writes back during the
#       truncate.
# In both, a clone of the file to offset 64 KiB of another one must end at
# 64 KiB + 1000, and bytes 1000 to 3000 must be zeroes after an extend.
#
#   truncate_inline.sh SCRATCH_DIR
#
# Example:
#   truncate_inline.sh /mnt/t7
set -u
case "${1:-}" in -h|--help|"") sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0;; esac
W=$1; mkdir -p "$W/mnt"; img=$W/a.img; mnt=$W/mnt
cat > "$W/t.py" <<'PY'
import ctypes, fcntl, os, struct, subprocess, sys, threading
mode, m = sys.argv[1], sys.argv[2]
N, ROUNDS = 49, {"I": 1, "J": 6}[mode]
libc = ctypes.CDLL(None, use_errno=True)
libc.sync_file_range.argtypes = [ctypes.c_int, ctypes.c_longlong, ctypes.c_longlong, ctypes.c_uint]
libc.mmap.restype = ctypes.c_void_p
libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_long]
libc.munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
OLD, NEW = b"\xab" * 3000, 1000
BLOCK = os.statvfs(m).f_bsize


def sh(*a):
    return subprocess.run(a, check=True, capture_output=True, text=True).stdout


def last_page(fd):    # mmap.mmap() refuses to map past EOF
    p = libc.mmap(None, BLOCK, 1, 1, fd, 0)    # PROT_READ, MAP_SHARED
    if p == ctypes.c_void_p(-1).value:
        sys.exit("mmap failed")
    data = ctypes.string_at(p, BLOCK)
    libc.munmap(p, BLOCK)
    return data


def rfer():
    for l in sh("btrfs", "qgroup", "show", "--raw", m).split("\n"):
        if l.startswith("0/5"):
            return int(l.split()[1])


def inline(fd):    # FIEMAP: one compressed inline extent?
    b = bytearray(struct.pack("=QQLLLL", 0, 1 << 40, 1, 0, 1, 0) + bytes(56))
    fcntl.ioctl(fd, 0xC020660B, b)
    return struct.unpack_from("=L", b, 32 + 40)[0] & 0x208 == 0x208


failed = bad = stop = 0
cur = -1


def flusher():
    while not stop:
        if cur >= 0:
            libc.sync_file_range(cur, 0, 0, 7)


def wrong(what):
    global bad
    bad += 1
    if bad <= 8:
        print(f"BAD {mode} {what}")


if mode == "J":
    t = threading.Thread(target=flusher)
    t.start()
files = []
try:
    for h in range(N):
        for r in range(ROUNDS):
            f = f"{m}/{mode}{h}.{r}"
            fd = os.open(f, os.O_RDWR | os.O_CREAT, 0o644)
            os.write(fd, OLD)
            os.fsync(fd)
            if h == r == 0 and not inline(fd):
                wrong("the file has no compressed inline extent")
            os.sync()
            sh("btrfs", "qgroup", "limit", str(rfer() + h * 4096), "0/5", m)
            try:
                if mode == "J":
                    try:
                        os.pwrite(fd, OLD, 0)    # can fail at the limit too
                    except OSError:
                        pass
                    cur = fd
                os.ftruncate(fd, NEW)
            except OSError as e:
                failed += 1
                wrong(f"headroom {h * 4096}: {e.strerror}, size {os.fstat(fd).st_size}")
            cur = -1
            os.sync()
            open("/proc/sys/vm/drop_caches", "w").write("3")
            size = os.fstat(fd).st_size
            page = last_page(fd)
            if page[:size] != OLD[:size]:
                wrong(f"headroom {h * 4096}: wrong data")
            if any(page[size:]):
                wrong(f"headroom {h * 4096}: {BLOCK - size - page[size:].count(0)} old bytes past EOF through mmap")
            sh("btrfs", "qgroup", "limit", "none", "0/5", m)
            if size == NEW:
                files.append((h, fd, f))
            else:
                os.close(fd)
finally:
    stop = 1
for h, fd, f in files:
    c = os.open(f + ".clone", os.O_RDWR | os.O_CREAT, 0o644)
    os.ftruncate(c, 65536)
    fcntl.ioctl(c, 0x4020940D, struct.pack("=qQQQ", fd, 0, 0, 65536))    # FICLONERANGE
    s = os.fstat(c).st_size
    if s != 65536 + NEW or os.pread(c, 8192, 65536) != OLD[:NEW]:
        wrong(f"headroom {h * 4096}: clone to 64 KiB has size {s}")
    z = os.open(f + ".clone0", os.O_RDWR | os.O_CREAT, 0o644)
    fcntl.ioctl(z, 0x40049409, fd)    # FICLONE
    if os.pread(z, 8192, 0) != OLD[:NEW]:
        wrong(f"headroom {h * 4096}: clone to 0 differs")
    for x in fd, z:
        os.ftruncate(x, 3000)
        os.fsync(x)
os.sync()
open("/proc/sys/vm/drop_caches", "w").write("3")
for h, fd, f in files:
    for n in f, f + ".clone0":
        with open(n, "rb") as x:
            if x.read() != OLD[:NEW] + bytes(3000 - NEW):
                wrong(f"headroom {h * 4096}: old data in {n[len(m):]} after an extend")
print(f"RESULT {mode}: {failed} of {N * ROUNDS} truncates failed, bad={bad}")
PY
for t in I J; do
	echo "=== $t"
	rm -f "$img"; truncate -s 1G "$img"; mkfs.btrfs -q -f "$img"
	mount -o loop,compress=zlib,max_inline=2048 "$img" "$mnt" || exit 1
	btrfs quota enable "$mnt"; btrfs quota rescan -w "$mnt" >/dev/null
	python3 "$W/t.py" $t "$mnt" || echo "BAD $t: the test itself failed"
	umount "$mnt"; btrfs check "$img" > "$W/check" 2>&1 || { echo "BAD btrfs check $t"; tail -5 "$W/check"; }
done
echo "=== end"
