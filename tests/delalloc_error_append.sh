# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a write next to data that
# writeback could not store must not zero that data in the page cache.
#
# When writeback cannot allocate a cluster (ENOMEM), fsync() reports it and the
# folio stays in the page cache, clean, with the data.  With clusters up to
# a page the cluster becomes a hole again.  A write into a hole zeroes the part
# of the new cluster that it does not cover, which must not hit that data.
# For each of $CLUSTERS up to 4096, with /proc/thread-self/fail-nth at 1, 2, 3,
# ... until fsync() no longer reaches the injected failure:
#   append  write 100 bytes, fsync() fails, append 100 bytes
#   middle  write a page, fsync() fails, write 512 bytes into the middle
#   head    write a page, fsync() fails, write the first 512 bytes
# The file must read back with both writes right away, and also after an
# fsync() without an error and a remount.  There, clusters that the second write
# did not touch may be zeroes: fsync() has reported their data as lost.
# Needs CONFIG_FAULT_INJECTION, FAILSLAB, FAIL_PAGE_ALLOC and
# FAULT_INJECTION_DEBUG_FS (the "debug" flavour of build_kernel.sh).
#
# Example:
#   CLUSTERS="1024 4096" tests/run_guest_script.sh BUILD WORK tests/delalloc_error_append.sh
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
for f in failslab fail_page_alloc; do
	echo N > /sys/kernel/debug/$f/ignore-gfp-wait
	echo 0 > /sys/kernel/debug/$f/verbose
done
echo 0 > /sys/kernel/debug/fail_page_alloc/min-order
IMG=/mnt/errappend.img
cat > "$W/errappend.py" <<'PY'
import json, os, sys
what, m, log = sys.argv[1:4]
cs = os.statvfs(m).f_frsize
A, B = b"\x41", b"\x42"
CASES = {	# first write, offset and data of the second
    "append": (A * 100, 100, B * 100),
    "middle": (A * 4096, 1536, B * 512),
    "head": (A * 4096, 0, B * 512),
}
def want(case):
    first, off, second = CASES[case]
    return first[:off] + second + first[off + len(second):]
bad = 0
if what == "write":
    nth = os.open("/proc/thread-self/fail-nth", os.O_RDWR)
    done = []
    for case in CASES:
        failed = 0
        for n in range(1, 200):
            name = "%s.%d" % (case, n)
            fd = os.open(os.path.join(m, name), os.O_CREAT | os.O_RDWR, 0o644)
            # a non-resident file: allocate a block, then make it all a hole
            os.pwrite(fd, B * 8192, 0)
            os.fsync(fd)
            os.ftruncate(fd, 0)
            if case != "append":
                os.ftruncate(fd, 8192)
            os.pwrite(fd, CASES[case][0], 0)
            os.pwrite(nth, str(n).encode(), 0)
            try:
                os.fsync(fd)
                err = 0
            except OSError as e:
                err = e.errno
            try:
                left = int(os.pread(nth, 32, 0).strip() or 0)
            except OSError:
                left = 0
            os.pwrite(nth, b"0", 0)
            failed += bool(err)
            os.pwrite(fd, CASES[case][2], CASES[case][1])
            size = len(want(case))
            if os.pread(fd, size, 0) != want(case):
                bad += 1
                if bad < 6:
                    print("BAD %s: wrong data in the page cache, fsync() had failed with %d" % (name, err))
            os.fsync(fd)
            os.close(fd)
            done.append(name)
            if left:
                break
        print("%s: %d of %d fsync calls failed" % (case, failed, n))
        if not failed:
            print("BAD %s: no injected failure" % case)
            bad += 1
    json.dump(done, open(log, "w"))
else:
    for name in json.load(open(log)):
        case = name.split(".")[0]
        with open(os.path.join(m, name), "rb") as f:
            data = f.read(len(want(case)))
        _, off, second = CASES[case]
        for at in range(0, len(want(case)), cs):
            here = data[at:at + cs]
            if here == want(case)[at:at + cs]:
                continue
            untouched = at + cs <= off or at >= off + len(second)
            if untouched and here == bytes(len(here)):
                continue
            bad += 1
            if bad < 6:
                print("BAD %s: wrong data at %d after the remount" % (name, at))
sys.exit(bool(bad))
PY
for cs in $CLUSTERS; do
	tag="error append c$cs"
	if [ "$cs" -gt 4096 ]; then
		echo "SKIP: $tag: the cluster is larger than a page"
		continue
	fi
	mark "$tag"
	rm -f $IMG; truncate -s 128M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	if python3 "$W/errappend.py" write "$M" "$W/errappend-$cs"; then
		echo "PASS: $tag page cache"
	else
		fail "$tag page cache"
	fi
	umount "$M"
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag remount"; continue; }
	if python3 "$W/errappend.py" check "$M" "$W/errappend-$cs"; then
		echo "PASS: $tag disk"
	else
		fail "$tag disk"
	fi
	umount "$M"
done
rm -f $IMG
DMESG_IGNORE="${DMESG_IGNORE:+$DMESG_IGNORE|}FAULT_INJECTION" dmesg_check
echo "### done"
