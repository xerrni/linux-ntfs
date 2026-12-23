# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): when a short buffered write
# into a hole cannot zero the rest of the cluster its copy stopped in, a
# later fsync() must report the error.
#
# The write itself returns the bytes it copied.  ntfs only logged the
# failure and set the volume's error flag, which ntfs_file_fsync() does not
# look at, so fsync() returned 0 although the rest of the cluster may read
# back old disk contents.
# For each of $CLUSTERS: a file with a hole, then pwrite() of 2.5 clusters
# (at least 16 KiB) into the hole from a buffer whose readable part ends
# 5096 bytes in, with /proc/thread-self/fail-nth set to 1, 2, 3, ... until
# the write no longer reaches the injected failure.  An attempt failed the
# zeroing when its injected failure has iomap_zero_range() under the
# buffered write's ->iomap_end() in its stack trace and ntfs logged "Failed
# to zero"; its write must return 5096 and the next fsync() must fail.
# The ->iomap_end() is ntfs_write_iomap_end(), or since the rebase onto
# ntfs-next with the mrec_lock fix ntfs_buffered_write_iomap_end(), which
# the compiler inlines into ntfs_write_iomap_next(), so the trace may show
# only that. ->iomap_begin() zeroes under ntfs_write_iomap_next() too, but
# only the ->iomap_end() zeroing logs "Failed to zero".
# With clusters larger than a page at least one attempt must hit it.  With
# smaller ones the rest of the cluster lies in the folio the copy stopped
# in, so the zeroing may allocate nothing that can fail.  Then ntfsck -n.
# Then the same with errors=remount-ro: the failure is no error of the volume,
# since writeback zeroes the cluster, so another file must still take a write
# and an fsync().  An injected failure elsewhere may make the volume read-only;
# the test then goes on with the next one on a fresh volume.
# Needs CONFIG_FAULT_INJECTION, FAILSLAB, FAIL_PAGE_ALLOC and
# FAULT_INJECTION_DEBUG_FS (the "debug" flavour of build_kernel.sh).
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
for f in failslab fail_page_alloc; do
	echo N > /sys/kernel/debug/$f/ignore-gfp-wait
	echo 2 > /sys/kernel/debug/$f/verbose	# 2: with the stack trace
done
echo 0 > /sys/kernel/debug/fail_page_alloc/min-order
# page cache folios are GFP_HIGHUSER_MOVABLE, which fail_page_alloc skips
# by default
echo N > /sys/kernel/debug/fail_page_alloc/ignore-gfp-highmem
IMG=/mnt/tailzero.img
NEXT=/mnt/tailzero.next
for cs in $CLUSTERS; do
for opt in continue remount-ro; do
	tag="tail zero failure c$cs"
	[ $opt = continue ] || tag="$tag errors=$opt"
	mark "$tag"
	echo "1 0" > $NEXT
while :; do
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; break; }
	mount -i -t ntfs -o loop,errors=$opt $IMG "$M" || { fail "$tag mount"; break; }
	python3 - "$M"/f "$cs" $opt $NEXT <<'PY'
import ctypes, errno, mmap, os, re, sys, time
path, cs = sys.argv[1], int(sys.argv[2])
ro = sys.argv[3] == "remount-ro"
first, before = map(int, open(sys.argv[4]).read().split())	# where to go on, hits so far
size = 16 * cs
off = 4 * cs
length = max(2 * cs + cs // 2, 16384)	# longer than COPY
copy = 4096 + 1000
libc = ctypes.CDLL(None, use_errno=True)
libc.pwrite.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_long]
libc.pwrite.restype = ctypes.c_ssize_t
libc.mprotect.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
# source buffer: COPY readable bytes, then a PROT_NONE page
pages = (copy + 4095) // 4096 + 1
m = mmap.mmap(-1, pages * 4096)
base = ctypes.addressof(ctypes.c_char.from_buffer(m))
start = base + (pages - 1) * 4096 - copy
ctypes.memset(start, 0x5c, copy)
if libc.mprotect(base + (pages - 1) * 4096, 4096, 0):
    sys.exit("mprotect failed")

NTH = os.open("/proc/thread-self/fail-nth", os.O_RDWR)
def nth(v=None):
    if v is not None:
        os.pwrite(NTH, str(v).encode(), 0)
        return
    try:
        return int(os.pread(NTH, 32, 0).strip() or 0)
    except OSError:	# the fault fired here, so the write did not reach it
        return 1

KMSG = os.open("/dev/kmsg", os.O_RDONLY | os.O_NONBLOCK)
def kmsg_new():
    """The kernel messages since the last call."""
    out = []
    while True:
        try:
            rec = os.read(KMSG, 8192)
        except BlockingIOError:
            return "\n".join(out)
        except BrokenPipeError:	# overwritten records; go on from the next
            continue
        out.append(rec.decode(errors="replace").split(";", 1)[-1])

def fsync_err(fd):
    try:
        os.fsync(fd)
        return 0
    except OSError as e:
        return e.errno

fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o644)
hits, bad = before, 0
other = os.open(path + ".other", os.O_RDWR | os.O_CREAT, 0o644)
def writable():
    try:
        os.pwrite(other, b"o" * 4096, 0)
        os.fsync(other)
        return True
    except OSError as e:
        if e.errno != errno.EROFS:
            raise
        return False
for n in range(first, 2000):
    # a hole from OFF on, initialized_size at the end of the file
    os.ftruncate(fd, 0)
    os.ftruncate(fd, size)
    os.pwrite(fd, b"\x01", size - 1)
    fsync_err(fd)	# also takes any error an earlier attempt left
    os.lseek(KMSG, 0, os.SEEK_END)
    nth(n)
    r = libc.pwrite(fd, start, length, off)
    e = ctypes.get_errno() if r < 0 else 0
    left = nth()
    nth(0)
    if left:	# n is past the last fault site of the write
        break
    log = kmsg_new()
    # ntfs_error() lets through 10 messages in 5 s for all of ntfs; other
    # fault sites log errors too, so wait long enough for the "Failed to
    # zero" of a later attempt not to be dropped
    time.sleep(0.6 * log.count("ntfs: "))
    i = log.find("FAULT_INJECTION: forcing a failure")
    trace = log[i:] if i >= 0 else ""
    # only the zeroing calls iomap_zero_range() under ->iomap_end()
    if not re.search(r"ntfs_(buffered_)?write_iomap_end|ntfs_write_iomap_next",
                     trace) or \
            "iomap_zero_range" not in trace or "Failed to zero [" not in log:
        if ro and not writable():
            open(sys.argv[4], "w").write(f"{n + 1} {hits}")
            sys.exit(4)
        continue
    hits += 1
    err = fsync_err(fd)
    print(f"fail-nth {n}: the zeroing failed, pwrite returned {r}"
          f"{' (' + errno.errorcode.get(e, str(e)) + ')' if e else ''},"
          f" fsync returned {errno.errorcode.get(err, err) if err else 0}")
    if r != copy:
        print(f"FAIL: fail-nth {n}: pwrite returned {r}, want {copy}")
        bad += 1
    if not err:
        print(f"FAIL: fail-nth {n}: fsync() did not report the failed zeroing")
        bad += 1
    if ro and not writable():
        print(f"FAIL: fail-nth {n}: the failed zeroing made the volume read-only")
        sys.exit(1)
print(f"{n - 1} fault sites in the write, {hits} of them in the zeroing")
os.close(fd)
need = cs > mmap.PAGESIZE
if need and not hits:
    print("FAIL: no injected failure reached iomap_zero_range() under the write's ->iomap_end()")
sys.exit(1 if bad or (need and not hits) else 0)
PY
	rc=$?
	umount "$M"
	[ "$rc" = 4 ] || break
done
	if [ "$rc" = 0 ]; then echo "PASS: $tag"; else fail "$tag"; fi
	run_ntfsck $IMG "tailzero-c$cs-$opt"
done
done
rm -f $IMG $NEXT
DMESG_IGNORE="${DMESG_IGNORE:+$DMESG_IGNORE|}FAULT_INJECTION" dmesg_check
echo "### done"
