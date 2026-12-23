#!/bin/bash
# truncate_mode.sh: a user without CAP_FSETID truncates a setuid and setgid
# file of root from 64 KiB to 20000 bytes, with an allocation failure injected
# at the 1st, 2nd, ... allocation. A truncate that fails but leaves the file
# smaller should still clear the two bits, as one that works does. Counts how
# often they stay, on btrfs and, for comparison, on ext4. ext4 keeps them on
# every kernel so far, so the script reports that as KNOWN, not as BAD. On btrfs
# the new size must come with a new mtime as well.
#
#   truncate_mode.sh SCRATCH_DIR
#
# Example:
#   truncate_mode.sh /mnt/t9
set -u
case "${1:-}" in -h|--help|"") sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0;; esac
W=$1; mkdir -p "$W/mnt"
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
for d in failslab fail_page_alloc; do
	echo N > /sys/kernel/debug/$d/ignore-gfp-wait
	echo 0 > /sys/kernel/debug/$d/verbose
done
echo 0 > /sys/kernel/debug/fail_page_alloc/min-order
echo "=== S"
python3 - "$W" <<'PY'
import collections, os, stat, subprocess, sys
W = sys.argv[1]
img, m = f"{W}/s.img", f"{W}/mnt"
OLD, NEW = 65536, 20000


def sh(cmd):
    r = subprocess.run(cmd, shell=True, capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"BAD S {cmd}: {r.stderr.strip()}")


for fs, mkfs in ("btrfs", "mkfs.btrfs -q -f"), ("ext4", "mkfs.ext4 -q -F"):
    res = collections.Counter()
    sh(f"truncate -s 1G {img}; {mkfs} {img}; mount -o loop {img} {m}")
    for n in range(1, 200):
        # so that the number of allocations does not depend on the last round
        sh(f"umount {m}; mount -o loop {img} {m}")
        f = f"{m}/f{n}"
        fd = os.open(f, os.O_RDWR | os.O_CREAT, 0o644)
        os.pwrite(fd, b"A" * OLD, 0)
        os.fsync(fd)
        os.fchmod(fd, 0o6777)
        os.utime(fd, (1, 1))
        r, w = os.pipe()
        pid = os.fork()
        if pid == 0:
            # fail-nth is per task: open it here, while still root
            nth = os.open("/proc/thread-self/fail-nth", os.O_RDWR)
            os.setgroups([])
            os.setresgid(1000, 1000, 1000)
            os.setresuid(1000, 1000, 1000)
            err = 0
            os.write(nth, str(n).encode())
            try:
                os.ftruncate(fd, NEW)
            except OSError as e:
                err = e.errno
            left = os.pread(nth, 16, 0).strip(b"\0\n").decode()
            os.write(w, f"{err} {left}".encode())
            os._exit(0)
        os.waitpid(pid, 0)
        err, left = os.read(r, 64).decode().split()
        os.close(r)
        os.close(w)
        st = os.fstat(fd)
        os.close(fd)
        if left != "0":
            break
        bits = "bits kept" if st.st_mode & (stat.S_ISUID | stat.S_ISGID) else "bits cleared"
        if st.st_size != OLD and st.st_mtime == 1:
            bits += ", old mtime"
        res[f"errno {err}, size {st.st_size}, {bits}"] += 1
        os.unlink(f)
        if os.statvfs(m).f_flag & os.ST_RDONLY:
            sh(f"umount {m}; {mkfs} {img}; mount -o loop {img} {m}")
    sh(f"umount {m}")
    kept = sum(v for k, v in res.items() if ("bits kept" in k or "old mtime" in k) and f"size {NEW}" in k and not k.startswith("errno 0"))
    print(f"{'BAD' if kept and fs == 'btrfs' else 'RESULT'} S {fs}: {'KNOWN ' if fs == 'ext4' else ''}{kept} failed truncates left the file smaller with the bits or the old mtime: {dict(res)}")
PY
echo "=== end"
