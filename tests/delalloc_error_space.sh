# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): what fallocate() and direct I/O
# promise must hold after writeback failed to allocate a cluster.
#
# For each of $CLUSTERS, an injected allocation failure (ENOMEM) hits
#   falloc  the fsync() of a page that was written into a hole and then covered
#           by fallocate().  When fallocate() returned 0, a write there must
#           still find its space on a full volume, also after a failed fsync()
#   direct  a direct write of a page into a hole of a file that was never
#           written there, which goes through the page cache.  When it returns an
#           error, a buffered read must return what a direct read does
# at every allocation that the call reaches.
# Needs CONFIG_FAULT_INJECTION, FAILSLAB, FAIL_PAGE_ALLOC and
# FAULT_INJECTION_DEBUG_FS (the "debug" flavour of build_kernel.sh).
#
# Example:
#   CLUSTERS="512 4096" tests/run_guest_script.sh BUILD WORK tests/delalloc_error_space.sh
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
for f in failslab fail_page_alloc; do
	echo N > /sys/kernel/debug/$f/ignore-gfp-wait
	echo 0 > /sys/kernel/debug/$f/verbose
done
echo 0 > /sys/kernel/debug/fail_page_alloc/min-order
IMG=/mnt/errspace.img
cat > "$W/errspace.py" <<'PY'
import mmap, os, sys
what, m = sys.argv[1:3]
NTH = os.open("/proc/thread-self/fail-nth", os.O_RDWR)
def inject(n, call):
    """Return the error of call() with allocation n failing, and if it was reached."""
    os.pwrite(NTH, str(n).encode(), 0)
    err = 0
    try:
        call()
    except OSError as e:
        err = e.errno
    try:
        left = int(os.pread(NTH, 32, 0).strip() or 0)
    except OSError:
        left = 0
    os.pwrite(NTH, b"0", 0)
    return err, not left
failed = bad = 0
if what == "falloc":
    fds = []
    for n in range(1, 100):
        fd = os.open("%s/a%d" % (m, n), os.O_CREAT | os.O_RDWR, 0o644)
        os.ftruncate(fd, 1 << 20)
        os.pwrite(fd, b"a" * 4096, 65536)
        os.posix_fallocate(fd, 65536, 4096)
        err, reached = inject(n, lambda: os.fsync(fd))
        failed += bool(err)
        fds.append((n, fd, err))
        if not reached:
            break
    g = os.open(m + "/fill", os.O_CREAT | os.O_WRONLY, 0o644)
    for size in (1 << 20, 65536, 4096, 512):
        try:
            while True:
                os.write(g, b"x" * size)
                os.fsync(g)
        except OSError:
            pass
    for n, fd, err in fds:
        try:
            os.pwrite(fd, b"b" * 4096, 65536)
            os.fsync(fd)
        except OSError as e:
            bad += 1
            if bad < 6:
                print("BAD falloc %d: fsync() error %d, later write error %d" % (n, err, e.errno))
else:
    page = mmap.mmap(-1, 4096)
    page.write(b"d" * 4096)
    back = mmap.mmap(-1, 4096)
    for n in range(1, 200):
        p = "%s/d%d" % (m, n)
        fd = os.open(p, os.O_CREAT | os.O_RDWR, 0o644)
        os.pwrite(fd, b"a" * 8192, 0)		# not resident
        os.fsync(fd)
        os.ftruncate(fd, 0)
        os.ftruncate(fd, 1 << 20)
        d = os.open(p, os.O_RDWR | os.O_DIRECT)
        err, reached = inject(n, lambda: os.pwritev(d, [page], 0))
        if err:
            failed += 1
            cached = os.pread(fd, 4096, 0)
            os.preadv(d, [back], 0)
            if cached != back[:]:
                bad += 1
                if bad < 6:
                    print("BAD direct %d: error %d, buffered read %r, direct read %r" %
                          (n, err, cached[:4], back[:4]))
        os.close(d)
        os.close(fd)
        if not reached:
            break
print("%s: %d calls failed" % (what, failed))
sys.exit(bool(bad))
PY
for cs in $CLUSTERS; do
	for what in falloc direct; do
		tag="error space c$cs $what"
		mark "$tag"
		rm -f $IMG; truncate -s 64M $IMG
		mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
		mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
		if python3 "$W/errspace.py" $what "$M"; then echo "PASS: $tag"; else fail "$tag"; fi
		umount "$M"
	done
done
rm -f $IMG
DMESG_IGNORE="${DMESG_IGNORE:+$DMESG_IGNORE|}FAULT_INJECTION" dmesg_check
echo "### done"
