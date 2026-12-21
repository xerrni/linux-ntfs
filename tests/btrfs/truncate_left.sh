#!/bin/bash
# truncate_left.sh: a 64 KiB file with its first 8 KiB dirty is truncated to 20000
# bytes with an allocation failure injected at the 1st, 2nd, ... allocation. If
# the truncate fails and leaves the new size, extend the file to 64 KiB again,
# or write one block at 48 KiB, and mount again: the bytes past 20000 must be
# zeroes (but for that block) and "btrfs check" must find nothing.
#
#   truncate_left.sh SCRATCH_DIR
#
# Environment: FROM, the first allocation to fail (default 1).
#
# Example:
#   truncate_left.sh /mnt/t6
set -u
case "${1:-}" in -h|--help|"") sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0;; esac
W=$1; mkdir -p "$W/mnt"
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
for d in failslab fail_page_alloc; do
	echo N > /sys/kernel/debug/$d/ignore-gfp-wait
	echo 0 > /sys/kernel/debug/$d/verbose
done
echo 0 > /sys/kernel/debug/fail_page_alloc/min-order
echo "=== L"
python3 - "$W" <<'PY'
import os, subprocess, sys
W = sys.argv[1]
img, m = f"{W}/l.img", f"{W}/mnt"
OLD, NEW = 65536, 20000
data = bytes(i // 4096 + 1 for i in range(OLD))


def sh(cmd):
    return subprocess.run(cmd, shell=True, capture_output=True, text=True)


def clear(nth):
    try:
        os.write(nth, b"0")
    except OSError:
        os.write(nth, b"0")


res, hit = {}, {}
for feat in "no-holes", "^no-holes":
    for how in "extend", "write":
        for n in range(int(os.environ.get("FROM", 1)), 200):
            sh(f"umount {m}; rm -f {img}; truncate -s 1G {img}; mkfs.btrfs -q -f -O {feat} {img}; mount -o loop {img} {m}")
            if not os.path.ismount(m):
                sys.exit("BAD L cannot mount btrfs")
            fd = os.open(f"{m}/f", os.O_RDWR | os.O_CREAT, 0o644)
            os.pwrite(fd, data, 0)
            os.fsync(fd)
            os.pwrite(fd, data[:8192], 0)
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
            hit[left == "0"] = hit.get(left == "0", 0) + 1
            if left != "0":
                os.close(fd)
                break
            if os.statvfs(m).f_flag & os.ST_RDONLY:
                kind = "aborted"
            elif not err:
                kind = "ok"
            else:
                size = os.fstat(fd).st_size
                kind = f"errno {err}, size {size}"
                want = data[:size]
                if size == NEW and how == "extend":
                    os.ftruncate(fd, OLD)
                    want = data[:NEW] + bytes(OLD - NEW)
                elif size == NEW:
                    os.pwrite(fd, b"\xee" * 4096, 49152)
                    want = data[:NEW] + bytes(49152 - NEW) + b"\xee" * 4096
                try:
                    os.fsync(fd)
                except OSError:
                    os.fsync(fd)
                os.close(fd)
                fd = -1
                sh(f"umount {m}; mount -o loop {img} {m}")
                got = open(f"{m}/f", "rb").read()
                if got != want:
                    kind += f", BAD {sum(a != b for a, b in zip(got, want))} bytes of old data after a mount"
                sh(f"umount {m}")
                r = sh(f"btrfs check {img}")
                if r.returncode:
                    kind += ", check: " + "; ".join(l.strip() for l in (r.stdout + r.stderr).split("\n") if "errors" in l and "inode" in l)
            if fd >= 0:
                os.close(fd)
            key = (feat, how, kind)
            res[key] = res.get(key, []) + [n]
sh(f"umount {m}")
bad = 0
for (feat, how, kind), ns in res.items():
    b = "BAD" in kind or "check:" in kind
    bad += b * len(ns)
    print(f"{'BAD' if b else 'RESULT'} L {feat} {how}: {kind} (nth {ns})")
print(f"RESULT L: bad={bad}, failure reached: {hit}")
PY
echo "=== end"
