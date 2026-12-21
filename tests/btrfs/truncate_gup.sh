#!/bin/bash
# truncate_gup.sh: the last folio below the new size is dirtied by an O_DIRECT
# read into a shared mapping, after writeback cleaned it, so that btrfs has to
# reserve space for it later ("fixup"). Then the file is truncated with an
# allocation failure injected at the 1st, 2nd, ... allocation. Whatever size a
# failed truncate leaves, the bytes below the new size must be the ones that
# were read into the mapping, also after a mount.
#
# The read comes from a device-mapper device that is suspended until the file
# was synced. The file is large, to keep the worker that reserves the space busy.
#
# Losses after a truncate that worked are counted apart, as KNOWN: btrfs
# for-next has them on its own (2 of 120 truncates at fbedd949320), with
# "marked dirty without notifying the fs" from the fsync that follows, or from
# the writeback in the truncate itself, which then fails with EUCLEAN.
#
#   truncate_gup.sh SCRATCH_DIR
#
# Environment: FROM and TO, the first and last allocation to fail (default 1
# and 30); MIB, the size of the file (default 8).
#
# Example:
#   TO=10 truncate_gup.sh /mnt/t7
set -u
case "${1:-}" in -h|--help|"") sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0;; esac
W=$1; mkdir -p "$W/mnt"
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
for d in failslab fail_page_alloc; do
	echo N > /sys/kernel/debug/$d/ignore-gfp-wait
	echo 0 > /sys/kernel/debug/$d/verbose
done
echo 0 > /sys/kernel/debug/fail_page_alloc/min-order
echo "=== G"
modprobe dm-mod 2> /dev/null
if ! command -v dmsetup > /dev/null; then
	echo "BAD G no dmsetup"
	exit 0
fi
python3 - "$W" <<'PY'
import collections, errno, functools, mmap, os, subprocess, sys, threading, time
print = functools.partial(print, flush=True)
W = sys.argv[1]
img, src, m = f"{W}/g.img", f"{W}/src.img", f"{W}/mnt"
OLD = int(os.environ.get("MIB", 8)) << 20
NEW = OLD - 8192 + 100    # inside the last page but one


def sh(cmd):
    r = subprocess.run(cmd, shell=True, capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"BAD G {cmd}: {r.stderr.strip()}")
    return r.stdout.strip()


def clear(nth):
    try:
        os.write(nth, b"0")
    except OSError:
        os.write(nth, b"0")


with open(src, "wb") as f:
    f.write(b"D" * OLD)
loop = sh(f"losetup -f --show {src}")
sh(f"dmsetup create --noudevsync gup --table '0 {OLD >> 9} linear {loop} 0'")
sh("dmsetup mknodes")
sh(f"truncate -s 1G {img}; mkfs.btrfs -q -f {img}; mount -o loop {img} {m}")
res, bad, known = collections.Counter(), 0, 0
for n in range(int(os.environ.get("FROM", 1)), int(os.environ.get("TO", 30)) + 1):
    fd = os.open(f"{m}/f{n}", os.O_RDWR | os.O_CREAT, 0o644)
    os.pwrite(fd, b"A" * OLD, 0)
    os.fsync(fd)
    mm = mmap.mmap(fd, OLD)
    sfd = os.open("/dev/mapper/gup", os.O_RDONLY | os.O_DIRECT)
    sh("dmsetup suspend --nolockfs --noflush gup")
    got = []
    t = threading.Thread(target=lambda: got.append(os.preadv(sfd, [mm], 0)))
    t.start()
    time.sleep(0.1)         # let the read pin the pages
    try:
        os.fsync(fd)
    except OSError as e:
        print(f"BAD G nth {n}: fsync while the read is in flight: {e.strerror}")
        bad += 1
    sh("dmsetup resume --noudevsync gup")
    t.join()
    if got != [OLD]:
        sys.exit(f"BAD G short read: {got}")
    nth = os.open("/proc/thread-self/fail-nth", os.O_RDWR)
    err = 0
    os.write(nth, str(n).encode())
    try:
        os.ftruncate(fd, NEW)
    except OSError as e:
        err = e.errno
    clear(nth)
    os.close(nth)
    size = os.fstat(fd).st_size
    live = os.pread(fd, OLD, 0)
    mm.close()
    os.close(sfd)
    res[(err, size)] += 1
    if os.statvfs(m).f_flag & os.ST_RDONLY:
        os.close(fd)
        res["aborted"] += 1
        sh(f"umount {m}; mkfs.btrfs -q -f {img}; mount -o loop {img} {m}")
        continue
    failed = err and err != errno.EUCLEAN
    tag = "BAD" if failed else "KNOWN"
    try:
        os.fsync(fd)
    except OSError as e:
        print(f"{tag} G nth {n}: errno {err}, size {size}, fsync after the truncate: {e.strerror}")
    os.close(fd)
    sh(f"umount {m}; mount -o loop {img} {m}")
    disk = open(f"{m}/f{n}", "rb").read()
    for what, d in ("before", live), ("after", disk):
        lost = sum(c != 0x44 for c in d[:NEW]) if d[:NEW] != b"D" * NEW else 0
        if lost:
            if failed:
                bad += 1
            else:
                known += 1
            first = next(i for i in range(NEW) if d[i] != 0x44)
            print(f"{tag} G nth {n}: errno {err}, size {size}, {lost} bytes lost from {first} {what} a mount")
    os.unlink(f"{m}/f{n}")
sh(f"umount {m}; dmsetup remove --noudevsync gup; losetup -d {loop}")
sys.stdout.flush()
print(f"RESULT G: bad={bad}, KNOWN losses from the for-next bug {known}, (errno, size): {dict(res)}")
PY
echo "=== end"
