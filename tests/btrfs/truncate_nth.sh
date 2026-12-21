#!/bin/bash
# truncate_nth.sh: a shrinking truncate of a cached 3000-byte compressed inline
# file with an allocation failure injected at the 1st, 2nd, ... allocation of
# ftruncate(). Whether it fails or not, the file must be 0xab over its whole
# size, which is 3000 or 1000, and still so after a one-byte write and a drop
# of the cache. Then the same with extents preallocated past EOF, without the
# write, so that "btrfs check" sees the inode as the truncate left it. After a
# transaction abort the file system is made again.
#
#   truncate_nth.sh SCRATCH_DIR
#
# Example:
#   truncate_nth.sh /mnt/t6
set -u
case "${1:-}" in -h|--help|"") sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0;; esac
W=$1; mkdir -p "$W/mnt"
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
for d in failslab fail_page_alloc; do
	echo N > /sys/kernel/debug/$d/ignore-gfp-wait
	echo 0 > /sys/kernel/debug/$d/verbose
done
echo 0 > /sys/kernel/debug/fail_page_alloc/min-order
echo "=== N"
python3 - "$W" <<'PY'
import ctypes, os, subprocess, sys
libc = ctypes.CDLL(None)
W = sys.argv[1]
img, m = W + "/n.img", W + "/mnt"
NTH = "/proc/thread-self/fail-nth"


def fresh():
    subprocess.run(["umount", m], capture_output=True)
    subprocess.run(f"rm -f {img}; truncate -s 1G {img}; mkfs.btrfs -q -f {img}; mount -o loop,compress=zlib,max_inline=2048 {img} {m}",
                   shell=True, check=True)


fresh()
kinds, bad, aborts = {}, 0, 0
for prealloc in False, True:
    for n in range(1, 3000):
        fd = os.open(f"{m}/n{n}{prealloc}", os.O_RDWR | os.O_CREAT, 0o644)
        os.write(fd, b"\xab" * 3000)
        if prealloc:
            libc.fallocate(fd, 1, ctypes.c_long(4096), ctypes.c_long(65536))
        os.fsync(fd)
        os.pread(fd, 4096, 0)
        nth = os.open(NTH, os.O_RDWR)
        err = None
        os.write(nth, str(n).encode())
        try:
            os.ftruncate(fd, 1000)
        except OSError as e:
            err = e.strerror
        left = int(os.pread(nth, 16, 0).strip(b"\0\n") or 0)
        os.write(nth, b"0")
        os.close(nth)
        got = os.pread(fd, 8192, 0)
        ro = os.statvfs(m).f_flag & os.ST_RDONLY
        what = f"{err}, size {len(got)}" + (", aborted" if ro else "")
        kinds[what] = kinds.get(what, 0) + 1
        ok = got == b"\xab" * len(got) and len(got) in (1000, 3000) and (err or len(got) == 1000)
        if ok and not ro and not prealloc:
            os.pwrite(fd, b"\xab", 0)
            os.fsync(fd)
            open("/proc/sys/vm/drop_caches", "w").write("3")
            again = os.pread(fd, 8192, 0)
            ok = again == got
            got = again
        if not ok:
            bad += 1
            print(f"BAD N fail-nth {n}: {what}: {sum(b != 0xab for b in got)} of {len(got)} bytes wrong")
        os.close(fd)
        if ro:
            aborts += 1
            fresh()
        if left:
            break
print(f"RESULT N: {sum(kinds.values())} truncates, bad={bad}, {aborts} aborts: {kinds}")
subprocess.run(["umount", m])
r = subprocess.run(["btrfs", "check", img], capture_output=True, text=True)
if r.returncode:
    print("BAD btrfs check:", r.stderr[-300:])
PY
echo "=== end"
