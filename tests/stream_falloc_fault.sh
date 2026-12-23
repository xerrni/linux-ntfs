# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): fallocate() of holes in a named
# stream, with every allocation of the call failing once (fail-nth). Clusters
# that were allocated and are not in the mapping pairs are lost when the
# stream goes away. Every attempt uses a new file, removes it after its inodes
# have left memory, and compares the free space that statfs() shows with that
# before. "lost" counts the attempts that lost clusters.
# When the update of the mapping pairs at the end of the call fails, a later
# sync() or fsync() has to write them, so each cluster size runs with both.
# The test prints every loss and fails when more than $MAX_LOST (default 0)
# attempts lost clusters.
# Needs the "debug" flavour of build_kernel.sh (fault injection).
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
for f in failslab fail_page_alloc; do
	echo N > /sys/kernel/debug/$f/ignore-gfp-wait
	echo 0 > /sys/kernel/debug/$f/verbose
done
echo 0 > /sys/kernel/debug/fail_page_alloc/min-order
IMG=/mnt/stream-falloc.img
for cs in $CLUSTERS; do for how in sync fsync; do
	tag="stream falloc fault $how c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 256M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop,streams_interface=windows $IMG "$M" || { fail "$tag mount"; continue; }
	python3 - "$M" "$cs" "$how" > "$W"/sff.txt <<'PY'
import ctypes, os, sys
m, cs, FSYNC = sys.argv[1], int(sys.argv[2]), sys.argv[3] == "fsync"
libc = ctypes.CDLL(None, use_errno=True)
libc.fallocate.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_longlong, ctypes.c_longlong]
NTH = os.open("/proc/thread-self/fail-nth", os.O_RDWR)
def settle():
    os.sync()
    with open("/proc/sys/vm/drop_caches", "w") as f:
        f.write("3")
def free():
    return os.statvfs(m).f_bfree
def attempt(n):
    p = f"{m}/f"
    open(p, "w").close()
    fd = os.open(p + ":s", os.O_RDWR | os.O_CREAT)
    for i in range(8):          # data between holes: eight steps
        os.pwrite(fd, b"x" * cs, (2 * i + 1) * cs)
    os.fsync(fd)
    os.pwrite(NTH, str(n).encode(), 0)
    r = libc.fallocate(fd, 0, 0, 16 * cs)
    e = ctypes.get_errno() if r else 0
    try:
        left = int(os.pread(NTH, 32, 0).strip() or 0)
    except OSError:
        left = 1
    os.pwrite(NTH, b"0", 0)
    if FSYNC:
        os.fsync(fd)
    os.close(fd)
    if not FSYNC:
        settle()
    os.unlink(p)
    settle()
    return e, left
attempt(100000)                 # the first file can grow the MFT
start = free()
lost = failed = 0
for n in range(1, 400):
    e, left = attempt(n)
    now = free()
    failed += bool(e)
    if now != start:
        lost += 1
        print(f"LOST site {n}: errno {e}, {(start - now) * os.statvfs(m).f_frsize // cs} clusters")
        start = now
    if left:
        break
print(f"END {n - 1} sites, {failed} failed, {lost} lost")
PY
	head -20 "$W"/sff.txt
	lost=$(sed -n 's/^END.* \([0-9]*\) lost$/\1/p' "$W"/sff.txt)
	if [ "${lost:-999}" -le "${MAX_LOST:-0}" ]; then
		echo "PASS: $tag"
	else
		fail "$tag: ${lost:-no result} attempts lost clusters"
	fi
	umount "$M"
done; done
rm -f $IMG
dmesg_check
echo "### done"
