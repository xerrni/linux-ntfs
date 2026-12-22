# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a hole punch that fails must
# leave the file as it was, in memory and on disk.
#
# ntfs_non_resident_attr_punch_hole() punched the range in the in-memory
# runlist and then wrote the mapping pairs; when that write failed, the
# runlist kept the hole while the MFT record still described the old runs,
# so the range read as zeroes until the inode was read again, and then read
# its old data.  Both cases run every fault site of the operation with
# /proc/thread-self/fail-nth set to 1, 2, 3, ...; after each attempt the
# file is read with the page cache dropped (an open file descriptor keeps
# the inode in memory) and again after a remount.  Both reads must give the
# new contents if the operation succeeded and the old ones if it failed; a
# failed compressed write may leave each compression block old or new, but
# the same in memory and on disk.
#
#   punch  fallocate(PUNCH_HOLE | KEEP_SIZE) of 256 KiB in the middle of a
#          1 MiB file, at every cluster size in $CLUSTERS.
#   zero   a 64 KiB overwrite with zeroes of a compressed file, which
#          ntfs_write_cb() turns into a hole punch of each compression
#          block, at the cluster sizes in $COMP_CLUSTERS (default
#          "512 4096"; compression needs <= 4 KiB).
# Needs the "debug" flavour of build_kernel.sh (fault injection).
# shardable
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
for f in failslab fail_page_alloc; do
	echo N > /sys/kernel/debug/$f/ignore-gfp-wait
	echo 0 > /sys/kernel/debug/$f/verbose
done
echo 0 > /sys/kernel/debug/fail_page_alloc/min-order
IMG=/mnt/pherr.img

scan() {	# scan KIND IMG CLUSTER_SIZE: run every fault site, print BAD/END lines
	python3 - "$1" "$2" "$M" "$3" <<'PY'
import ctypes, os, subprocess, sys
kind, img, m, cs = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
p = os.path.join(m, "F")
libc = ctypes.CDLL(None, use_errno=True)
libc.fallocate.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_longlong,
                           ctypes.c_longlong]
PUNCH = 0x01 | 0x02	# FALLOC_FL_KEEP_SIZE | FALLOC_FL_PUNCH_HOLE
SIZE, OFF, LEN = 1 << 20, 256 << 10, 256 << 10
if kind == "zero":
    SIZE, OFF, LEN = 256 << 10, 64 << 10, 64 << 10

def text(seed, n):
    out, i = [], 0
    while sum(map(len, out)) < n:
        out.append(("v%d line %d of the test file\n" % (seed, i)).encode())
        i += 1
    return b"".join(out)[:n]

def remount():
    subprocess.run(["umount", m], check=True)
    subprocess.run(["mount", "-i", "-t", "ntfs", "-o", "loop", img, m],
                   check=True)

def read():
    with open("/proc/sys/vm/drop_caches", "w") as f:
        f.write("3")
    return open(p, "rb").read()

def op(fd):
    if kind == "punch":
        if libc.fallocate(fd, PUNCH, OFF, LEN):
            return -ctypes.get_errno()
        return 0
    try:
        return os.pwrite(fd, bytes(LEN), OFF)
    except OSError as e:
        return -e.errno

NTH = os.open("/proc/thread-self/fail-nth", os.O_RDWR)
bad = failed = 0
for n in range(1, 1000):
    # a compressed file cannot be truncated: make a new one each time
    if os.path.exists(p):
        os.unlink(p)
    fd = os.open(p, os.O_WRONLY | os.O_CREAT, 0o644)
    if kind == "zero":
        os.setxattr(p, "system.ntfs_attrib_be", b"\x00\x00\x08\x00")
    os.pwrite(fd, text(n, SIZE), 0)
    os.fsync(fd)
    os.close(fd)
    remount()
    old = text(n, SIZE)
    new = old[:OFF] + bytes(LEN) + old[OFF + LEN:]
    # open before arming fail-nth: only the operation may hit the fault
    fd = os.open(p, os.O_WRONLY)
    os.pwrite(NTH, str(n).encode(), 0)
    r = op(fd)
    try:
        left = int(os.pread(NTH, 32, 0).strip() or 0)
    except OSError:
        left = 1
    os.pwrite(NTH, b"0", 0)
    want = new if r >= 0 else old
    if kind == "zero" and 0 < r < LEN:
        # a short write: the rest of the range keeps its old data
        want = old[:OFF] + bytes(r) + old[OFF + r:]
    if r < 0:
        failed += 1
    # the open fd keeps the inode, and with it the runlist, in memory
    cached = read()
    os.close(fd)
    remount()
    ondisk = read()
    ok = cached == want and ondisk == want
    if not ok and kind == "zero" and r < 0 and cached == ondisk:
        # the write replaces one compression block (16 clusters) at a time:
        # after a failure each block holds its old or its new data
        unit = 16 * cs
        ok = len(ondisk) == SIZE and all(
            ondisk[o:o + unit] in (old[o:o + unit], new[o:o + unit])
            for o in range(0, SIZE, unit))
    if not ok:
        def name(d):
            return "new" if d == new else "old" if d == old else "other"
        print("BAD", n, "returned", r, "expected", name(want), "read",
              name(cached), "then after a remount", name(ondisk))
        bad += 1
    if left:
        break
print("END", n - 1, "sites", failed, "failed", bad, "bad")
PY
}

for kind in ${KINDS:-punch zero}; do
	if [ "$kind" = punch ]; then sizes=${CLUSTERS:-512 4096 16384 65536}
	else sizes=${COMP_CLUSTERS:-512 4096}; fi
	for cs in $sizes; do
		tag="punch hole errors $kind c$cs"
		my_turn || continue
		mark "$tag"
		rm -f $IMG; truncate -s 64M $IMG
		mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
		mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
		scan "$kind" $IMG "$cs" > "$W"/ph-scan.txt 2>&1
		head -20 "$W"/ph-scan.txt
		if ! grep -q "^END" "$W"/ph-scan.txt; then
			fail "$tag: scan did not finish"
		elif grep -q "^BAD" "$W"/ph-scan.txt; then
			fail "$tag: a failed operation left the file different in memory and on disk"
		else
			echo "PASS: $tag"
		fi
		mountpoint -q "$M" && umount "$M"
		run_ntfsck $IMG "ph-$kind-c$cs"
	done
done
rm -f $IMG
dmesg_check
echo "### done"
