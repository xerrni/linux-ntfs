# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): two ways to lose the data of a
# compressed file.
#
# mapping: an empty file is mapped, then marked compressed, then written.  A
#   store through the mapping must be refused (SIGBUS): writeback would write
#   the page as it is over the compressed data.  The file must read back as
#   written after drop_caches.
# grow: a file of 100 bytes has its data in the MFT record.  A write of 600
#   more bytes moves it out, with /proc/thread-self/fail-nth set to 1, 2, 3, ...
#   until the write no longer reaches the injected failure.  After each one,
#   sync, drop_caches and read: the first 100 bytes must still be there.  The
#   free space holds 0x5a before, so clusters that were never written show it.
# For each of $CLUSTERS up to 4 KiB (no compression above), then ntfsck -n and a
# dmesg check.  "grow" needs the fault injection of the "debug" flavour of
# build_kernel.sh.
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
for f in failslab fail_page_alloc; do
	[ -d /sys/kernel/debug/$f ] || continue
	echo N > /sys/kernel/debug/$f/ignore-gfp-wait
	echo 0 > /sys/kernel/debug/$f/verbose
done
IMG=/mnt/small.img
cat > /mnt/small.py <<'PY'
import ctypes, os, signal, sys
m, what = sys.argv[1:]
ATTR = "system.ntfs_attrib_be", b"\0\0\x08\0"


def drop():
    os.sync()
    with open("/proc/sys/vm/drop_caches", "w") as f:
        f.write("3")


if what == "mapping":
    p = f"{m}/mapped"
    fd = os.open(p, os.O_RDWR | os.O_CREAT, 0o644)
    libc = ctypes.CDLL(None, use_errno=True)    # mmap.mmap() refuses an empty file
    libc.mmap.restype = ctypes.c_void_p
    libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_long]
    mm = libc.mmap(None, 65536, 3, 1, fd, 0)    # PROT_READ | PROT_WRITE, MAP_SHARED
    if mm == ctypes.c_void_p(-1).value:
        sys.exit(f"mmap: {os.strerror(ctypes.get_errno())}")
    os.setxattr(p, *ATTR)
    data = b"line of text 123" * 4096
    os.pwrite(fd, data, 0)
    os.fsync(fd)
    pid = os.fork()
    if not pid:
        ctypes.memset(mm + 8192, 0x21, 1)
        os._exit(0)
    st = os.waitpid(pid, 0)[1]
    refused = os.WIFSIGNALED(st) and os.WTERMSIG(st) == signal.SIGBUS
    drop()
    try:
        got = os.pread(fd, 65536, 0)
        bad = sum(a != b for a, b in zip(got, data)) + len(data) - len(got)
    except OSError as e:
        bad = e.strerror
    print(f"mapping: store {'refused' if refused else 'accepted'}, wrong bytes: {bad}")
    sys.exit(not refused or bad != 0)

fd = os.open(f"{m}/fill", os.O_WRONLY | os.O_CREAT, 0o644)
try:
    while True:
        os.write(fd, b"\x5a" * (1 << 20))
except OSError:
    pass
os.fsync(fd)
os.close(fd)
os.unlink(f"{m}/fill")
os.sync()
nth = os.open("/proc/thread-self/fail-nth", os.O_RDWR)
lost = failed = 0
for n in range(1, 400):
    p = f"{m}/g{n}"
    fd = os.open(p, os.O_RDWR | os.O_CREAT, 0o644)
    os.setxattr(p, *ATTR)
    os.pwrite(fd, b"a" * 100, 0)
    os.fsync(fd)
    os.pwrite(nth, str(n).encode(), 0)
    try:
        os.pwrite(fd, b"b" * 600, 100)
    except OSError:
        failed += 1
    try:
        left = int(os.pread(nth, 32, 0).strip() or 0)
    except OSError:
        left = 1
    os.pwrite(nth, b"0", 0)
    drop()
    try:
        got = os.pread(fd, 100, 0)
    except OSError as e:
        got = e.strerror
    if got != b"a" * 100:
        lost += 1
        print(f"fail-nth {n}: the first 100 bytes are gone: {got[:12]!r}")
    os.close(fd)
    os.unlink(p)
    if left > 1 or n - failed > 200:
        break
print(f"grow: {n} rounds, {failed} writes failed, {lost} lost the old data")
sys.exit(lost != 0)
PY
for cs in $CLUSTERS; do
	[ "$cs" -le 4096 ] || continue
	for part in ${PARTS:-mapping grow}; do
		[ "$part" = mapping ] || [ -d /sys/kernel/debug/failslab ] || continue
		tag="compressed small file $part c$cs"
		mark "$tag"
		rm -f $IMG; truncate -s 64M $IMG
		mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
		mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
		if python3 /mnt/small.py "$M" "$part"; then echo "PASS: $tag"; else fail "$tag"; fi
		umount "$M"
		run_ntfsck $IMG "small-$part-c$cs"
	done
done
rm -f $IMG
DMESG_IGNORE="${DMESG_IGNORE:+$DMESG_IGNORE|}FAULT_INJECTION" dmesg_check
echo "### done"
