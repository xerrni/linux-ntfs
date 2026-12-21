#!/bin/bash
# truncate_dirty.sh: a synced 64 KiB file is overwritten from 32 KiB on, and
# truncated to 20000 bytes before that reaches the disk, with an allocation
# failure injected at the 1st, 2nd, ... allocation. If the truncate fails and
# the file keeps its old size, count how often the overwrite is gone and the
# file has its old bytes back.
#
# btrfs drops the page cache past the new size before it can know that the
# truncate fails, so this loses data on every kernel so far. The script reports
# it as KNOWN, not as BAD.
#
#   truncate_dirty.sh SCRATCH_DIR
#
# Example:
#   truncate_dirty.sh /mnt/t8
set -u
case "${1:-}" in -h|--help|"") sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0;; esac
W=$1; mkdir -p "$W/mnt"
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
for d in failslab fail_page_alloc; do
	echo N > /sys/kernel/debug/$d/ignore-gfp-wait
	echo 0 > /sys/kernel/debug/$d/verbose
done
echo 0 > /sys/kernel/debug/fail_page_alloc/min-order
echo "=== D"
python3 - "$W" <<'PY'
import collections, os, subprocess, sys
W = sys.argv[1]
img, m = f"{W}/d.img", f"{W}/mnt"
OLD, NEW, FROM = 65536, 20000, 32768


def sh(cmd):
    r = subprocess.run(cmd, shell=True, capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"BAD D {cmd}: {r.stderr.strip()}")


def clear(nth):
    try:
        os.write(nth, b"0")
    except OSError:
        os.write(nth, b"0")


res = collections.Counter()
sh(f"truncate -s 1G {img}; mkfs.btrfs -q -f {img}; mount -o loop {img} {m}")
for n in range(1, 200):
    fd = os.open(f"{m}/f{n}", os.O_RDWR | os.O_CREAT, 0o644)
    os.pwrite(fd, b"A" * OLD, 0)
    os.fsync(fd)
    os.pwrite(fd, b"B" * (OLD - FROM), FROM)
    nth = os.open("/proc/thread-self/fail-nth", os.O_RDWR)
    err = 0
    os.write(nth, str(n).encode())
    try:
        os.ftruncate(fd, NEW)
    except OSError as e:
        err = e.errno
    left = os.pread(nth, 16, 0).strip(b"\0\n").decode()
    clear(nth)
    os.close(nth)
    if left != "0":
        os.close(fd)
        break
    size = os.fstat(fd).st_size
    what = f"errno {err}, size {size}"
    if err and size == OLD:
        tail = os.pread(fd, OLD, FROM)
        what += {b"B": ", overwrite kept", b"A": ", overwrite lost"}.get(tail[:1] if len(set(tail)) == 1 else b"", ", mixed")
    os.close(fd)
    res[what] += 1
    if os.statvfs(m).f_flag & os.ST_RDONLY:
        sh(f"umount {m}; mkfs.btrfs -q -f {img}; mount -o loop {img} {m}")
sh(f"umount {m}")
lost = sum(v for k, v in res.items() if "lost" in k or "mixed" in k)
print(f"RESULT D2: KNOWN lost overwrites {lost}: {dict(res)}")
PY
echo "=== end"
