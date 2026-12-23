# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a shrinking truncate of data
# that waits for writeback, with every allocation of the call failing once
# (fail-nth). The clusters reserved for that data must be given back exactly
# once, also when the truncate fails half way. Every attempt uses a new file,
# removes it, and compares the free space that statfs() shows with that before:
# less is a reservation that nobody gives back until the next mount, more is
# one given back twice. Layouts:
#   run    one run of data that is not on disk yet
#   mixed  clusters on disk, holes and data that is not on disk, in turn
# Needs the "debug" flavour of build_kernel.sh (fault injection).
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
for f in failslab fail_page_alloc; do
	echo N > /sys/kernel/debug/$f/ignore-gfp-wait
	echo 0 > /sys/kernel/debug/$f/verbose
done
echo 0 > /sys/kernel/debug/fail_page_alloc/min-order
IMG=/mnt/trunc-delalloc.img
for cs in $CLUSTERS; do
	tag="truncate delalloc fault c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 256M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	python3 - "$M" "$cs" > "$W"/tdf.txt <<'PY'
import os, sys
m, cs = sys.argv[1], int(sys.argv[2])
NTH = os.open("/proc/thread-self/fail-nth", os.O_RDWR)
def settle():
    os.sync()
    with open("/proc/sys/vm/drop_caches", "w") as f:
        f.write("3")
def free():
    return os.statvfs(m).f_bfree
def attempt(layout, n):
    p = f"{m}/f"
    fd = os.open(p, os.O_RDWR | os.O_CREAT | os.O_EXCL)
    if layout == "mixed":
        for i in range(0, 30, 3):       # on disk, hole, not on disk
            os.pwrite(fd, b"x" * cs, i * cs)
        os.fsync(fd)
        for i in range(2, 30, 3):
            os.pwrite(fd, b"y" * cs, i * cs)
    else:
        os.pwrite(fd, b"y" * 30 * cs, 0)
    err = 0
    os.pwrite(NTH, str(n).encode(), 0)
    try:
        os.ftruncate(fd, 14 * cs + cs // 2)
    except OSError as e:
        err = e.errno
    try:
        left = int(os.pread(NTH, 32, 0).strip() or 0)
    except OSError:
        left = 1
    os.pwrite(NTH, b"0", 0)
    os.close(fd)
    settle()
    os.unlink(p)
    settle()
    return err, left
for layout in "run", "mixed":
    attempt(layout, 100000)             # the first file can grow the MFT
    start = free()
    wrong = failed = 0
    for n in range(1, 400):
        err, left = attempt(layout, n)
        now = free()
        failed += bool(err)
        if now != start:
            wrong += 1
            print(f"BAD {layout} site {n}: errno {err}, {(now - start) * os.statvfs(m).f_frsize // cs:+d} clusters")
            start = now
        if left:
            break
    print(f"END {layout} {n - 1} sites, {failed} failed, {wrong} wrong")
PY
	head -20 "$W"/tdf.txt
	if [ "$(grep -c '^END' "$W"/tdf.txt)" = 2 ] && ! grep -q '^BAD' "$W"/tdf.txt; then
		echo "PASS: $tag"
	else
		fail "$tag"
	fi
	umount "$M"
	run_ntfsck $IMG "trunc-delalloc-c$cs"
done
rm -f $IMG
dmesg_check
echo "### done"
