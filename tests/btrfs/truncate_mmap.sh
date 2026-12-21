#!/bin/bash
# truncate_mmap.sh: one process stores a counter at offset 0 of a mapped
# 3000-byte compressed inline file while another truncates the file to 1000
# bytes with an allocation failure injected, so that most truncates fail and
# restore the size. A store must never be lost: the counter read back before
# the next store has to be the last value stored.
#
#   truncate_mmap.sh SCRATCH_DIR
#
# Environment: SECS (default 20).
#
# Example:
#   SECS=10 truncate_mmap.sh /mnt/t6
set -u
case "${1:-}" in -h|--help|"") sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0;; esac
W=$1; mkdir -p "$W/mnt"
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
for d in failslab fail_page_alloc; do
	echo N > /sys/kernel/debug/$d/ignore-gfp-wait
	echo 0 > /sys/kernel/debug/$d/verbose
done
echo 0 > /sys/kernel/debug/fail_page_alloc/min-order
echo "=== M"
truncate -s 1G "$W/m.img"; mkfs.btrfs -q -f "$W/m.img"
mount -o loop,compress=zlib,max_inline=2048 "$W/m.img" "$W/mnt"
SECS=${SECS:-20} python3 - "$W/mnt/f" <<'PY'
import mmap, os, struct, sys, time
f, secs = sys.argv[1], float(os.environ["SECS"])
fd = os.open(f, os.O_RDWR | os.O_CREAT, 0o644)
os.write(fd, b"\0" * 8 + b"\xab" * 2992)
os.fsync(fd)
r, w = os.pipe()
end = time.time() + secs
pid = os.fork()
if pid:
    os.close(w)
if pid == 0:
    m = mmap.mmap(fd, 3000)
    v = memoryview(m)[:8].cast("Q")
    last = lost = 0
    while True:
        for _ in range(2000):
            if v[0] != last:
                lost += 1
            last += 1
            v[0] = last
        if time.time() > end:
            break
    os.write(w, struct.pack("QQ", last, lost))
    os._exit(0)
def clear():    # the write itself allocates, so it can get the failure
    try:
        os.write(nth, b"0")
    except OSError:
        os.write(nth, b"0")


ok = failed = zeroed = wberr = 0
sizes = {}
n = 0
nth = os.open("/proc/thread-self/fail-nth", os.O_RDWR)
while time.time() < end:
    n = n % 12 + 1
    os.ftruncate(fd, 3000)
    os.pwrite(fd, b"\xab" * 2992, 8)
    try:
        os.fsync(fd)
    except OSError:    # writeback in the last truncate got the failure
        wberr += 1
        os.fsync(fd)
    os.write(nth, str(n).encode())
    try:
        os.ftruncate(fd, 1000)
        clear()
        ok += 1
    except OSError:
        clear()
        failed += 1
        size = os.fstat(fd).st_size
        sizes[size] = sizes.get(size, 0) + 1
        if b"\0" in os.pread(fd, 4096, 8):
            zeroed += 1
os.waitpid(pid, 0)
last, lost = struct.unpack("QQ", os.read(r, 16))
print(f"{'BAD' if lost or zeroed else 'RESULT'} M: {last} stores, {lost} lost; {failed} truncates failed, {ok} worked, {zeroed} failed ones with zeroes, {wberr} writeback errors, sizes after a failure {sizes}")
PY
umount "$W/mnt"; btrfs check "$W/m.img" > "$W/chk" 2>&1 || { echo "BAD btrfs check"; tail -5 "$W/chk"; }
echo "=== end"
