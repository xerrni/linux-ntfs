#!/bin/bash
# truncate_multi.sh: truncate a 64 KiB file to 20000 bytes with an allocation
# failure injected, while its first pages are dirty, readers fill the page
# cache and, in the second part, a process stores through a mapping below the
# new size. After a failure the file may have the old or the new size, but
# every byte up to that size must be the one written, also after the cache is
# dropped. If it has the new size, the bytes past it must read as zeroes once
# the file is extended.
#
#   truncate_multi.sh SCRATCH_DIR
#
# Environment: SECS per part (default 8).
#
# Example:
#   SECS=10 truncate_multi.sh /mnt/t6
set -u
case "${1:-}" in -h|--help|"") sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0;; esac
W=$1; mkdir -p "$W/mnt"
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
for d in failslab fail_page_alloc; do
	echo N > /sys/kernel/debug/$d/ignore-gfp-wait
	echo 0 > /sys/kernel/debug/$d/verbose
done
echo 0 > /sys/kernel/debug/fail_page_alloc/min-order
for part in readers readers+mmap; do
	for opt in compress=no compress-force=zlib; do
		echo "=== $part $opt"
		SECS=${SECS:-8} python3 - "$W" "$part" "$opt" <<'PY'
import mmap, os, random, signal, subprocess, sys, time
W, part, opt = sys.argv[1:]
img, m = f"{W}/p.img", f"{W}/mnt"
OLD, NEW = 65536, 20000
end = time.time() + float(os.environ["SECS"])
data = bytes(i // 4096 + 1 for i in range(OLD))
f = f"{m}/f"
fd, kids, skip = -1, [], set()
nth = os.open("/proc/thread-self/fail-nth", os.O_RDWR)


def stop():
    global fd, kids
    for k in kids:
        os.kill(k, signal.SIGKILL)
        os.waitpid(k, 0)
    kids = []
    if fd >= 0:
        os.close(fd)
    fd = -1
    subprocess.run(["umount", m], capture_output=True)


def fresh():
    global fd
    stop()
    subprocess.run(f"rm -f {img}; truncate -s 1G {img}; mkfs.btrfs -q -f {img}; mount -o loop,{opt} {img} {m}", shell=True, check=True)
    fd = os.open(f, os.O_RDWR | os.O_CREAT, 0o644)
    os.pwrite(fd, data, 0)
    os.fsync(fd)
    for kind in ["read"] * 3 + ["mmap"] * ("mmap" in part):
        pid = os.fork()
        if not pid:
            if kind == "read":
                r = os.open(f, os.O_RDONLY)
                while True:
                    os.pread(r, 4096, random.randrange(5, 16) * 4096)
                    os.posix_fadvise(r, 24576, 0, os.POSIX_FADV_DONTNEED)
            mm = mmap.mmap(fd, NEW)
            while True:
                mm[17000] = data[17000]    # in the page of the new size
        kids.append(pid)


def clear():
    try:
        os.write(nth, b"0")
    except OSError:
        os.write(nth, b"0")


kinds, bad, n, rounds, at = {}, 0, 0, 0, {}


def check(when, size):
    global bad
    got = os.pread(fd, OLD, 0)
    if got != data[:size]:
        wrong = sorted({i // 4096 for i in range(len(got)) if got[i] != data[i]})
        bad += 1
        if bad <= 5:
            print(f"BAD {when}: size {size}, read {len(got)}, wrong pages {wrong}, {got.count(0)} zeroes")


fresh()
while time.time() < end:
    n = n % 24 + 1
    if n in skip:
        continue
    rounds += 1
    os.pwrite(fd, data, 0)
    try:
        os.fsync(fd)
    except OSError:
        os.fsync(fd)
    if rounds % 2:
        os.pwrite(fd, data[:8192], 0)    # dirty below the new size
    os.write(nth, str(n).encode())
    err = 0
    try:
        os.ftruncate(fd, NEW)
    except OSError as e:
        err = e.errno
    clear()
    if os.statvfs(m).f_flag & os.ST_RDONLY:
        skip.add(n)
        fresh()
        continue
    size = os.fstat(fd).st_size
    kinds[(err, size)] = kinds.get((err, size), 0) + 1
    if err:
        at.setdefault(n, set()).add((err, size))
    check(f"nth {n} err {err}", size)
    if err:
        if rounds % 4 == 0:
            try:
                os.fsync(fd)    # may report the injected failure
            except OSError:
                os.fsync(fd)
            open("/proc/sys/vm/drop_caches", "w").write("3")
            check(f"nth {n} err {err} from disk", size)
        if size == NEW:
            os.ftruncate(fd, OLD)
            if any(os.pread(fd, OLD, NEW)):
                bad += 1
                print(f"BAD nth {n} err {err}: old data past the size after an extend")
stop()
print(f"RESULT {part}: {rounds} truncates, bad={bad}, aborts at {sorted(skip)}, (errno, size): {kinds}, at {at}")
r = subprocess.run(["btrfs", "check", img], capture_output=True, text=True)
if r.returncode:
    print("BAD btrfs check:", (r.stdout + r.stderr)[-900:])
PY
	done
done
echo "=== end"
