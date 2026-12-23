#!/bin/bash
# truncate_prealloc.sh: truncate a 64 KiB file that has 512 MiB preallocated
# past EOF, over and over, while snapshots are taken. A truncate that has more
# than 32 MiB to drop can end its transaction before it is done, and the
# snapshot shows what is on disk then, as a crash would. The file must have its
# old size or the new one there, not the start of a preallocated extent. Also
# checks that a file cut to 1000 bytes before its writeback is stored inline.
#
#   truncate_prealloc.sh SCRATCH_DIR
#
# Environment: SECS, how long to run each of the two sizes (default 15).
#
# Example:
#   SECS=30 truncate_prealloc.sh /mnt/t10
set -u
case "${1:-}" in -h|--help|"") sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0;; esac
W=$1; mkdir -p "$W/mnt"
echo "=== P"
python3 - "$W" "${SECS:-15}" <<'PY'
import collections, ctypes, os, subprocess, sys, threading, time
W, secs = sys.argv[1], float(sys.argv[2])
img, m = f"{W}/p.img", f"{W}/mnt"
libc = ctypes.CDLL(None, use_errno=True)
KEEP_SIZE, OLD = 1, 65536


def sh(cmd):
    r = subprocess.run(cmd, shell=True, capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"BAD P {cmd}: {r.stderr.strip()}")


sh(f"rm -f {img}; truncate -s 1G {img}; mkfs.btrfs -q -f {img}; mount -o loop {img} {m}")
fd = os.open(f"{m}/f", os.O_RDWR | os.O_CREAT, 0o644)
os.pwrite(fd, b"A" * OLD, 0)
os.ftruncate(fd, 1000)
os.fsync(fd)
os.close(fd)
inline = "inline" in subprocess.run(["filefrag", "-v", f"{m}/f"], capture_output=True, text=True).stdout
print(f"{'RESULT' if inline else 'BAD'} P 64 KiB written and cut to 1000 bytes: {'' if inline else 'not '}inline")
sh(f"umount {m}")
for new in OLD, 20000:
    sh(f"rm -f {img}; truncate -s 32G {img}; mkfs.btrfs -q -f {img}; mount -o loop {img} {m}; btrfs subvolume create {m}/s")
    stop, rounds, errors = False, 0, 0

    def work():
        global rounds, errors
        n = 0
        while not stop:
            n += 1
            try:
                fd = os.open(f"{m}/s/f{n % 8}", os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
            except OSError:
                errors += 1
                time.sleep(0.2)
                continue
            try:
                os.pwrite(fd, b"A" * OLD, 0)
                os.fsync(fd)
                # one extent for each call, so that there are many to drop
                for off in range(0, 512 << 20, 4 << 20):
                    if libc.fallocate(fd, KEEP_SIZE, ctypes.c_long(off + OLD), ctypes.c_long(4 << 20)):
                        raise OSError
                os.ftruncate(fd, new)
                rounds += 1
            except OSError:    # deleted snapshots still hold the space
                errors += 1
                time.sleep(0.2)
            os.close(fd)

    t = threading.Thread(target=work)
    t.start()
    end, sizes, snaps = time.time() + secs, collections.Counter(), 0
    while time.time() < end:
        sh(f"btrfs subvolume snapshot -r {m}/s {m}/snap")
        for f in os.listdir(f"{m}/snap"):
            sizes[os.stat(f"{m}/snap/{f}").st_size] += 1
        sh(f"btrfs subvolume delete {m}/snap")
        snaps += 1
    stop = True
    t.join()
    sh(f"umount {m}")
    big = {k: v for k, v in sizes.items() if k > OLD}
    print(f"{'BAD' if big else 'RESULT'} P truncate to {new}: {rounds} rounds, {snaps} snapshots, {sum(big.values())} sizes past {OLD}"
          + (f", up to {max(big)}" if big else "") + (f", {errors} rounds without space" if errors else ""))
PY
echo "=== end"
