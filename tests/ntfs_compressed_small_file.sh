# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): two ways to lose the data of a
# compressed file.
#
# mapping: an empty file is mapped, then marked compressed, then written.  A
#   store through the mapping must be refused (SIGBUS): writeback would write
#   the page as it is over the compressed data.  The file must read back as
#   written after drop_caches.
# grow: files of 100 bytes in a compressed directory, made with ntfs-3g, so that
#   their data is in the MFT record (with this driver, setting the attribute
#   moves it out at once).  A write of 600 more bytes moves it out, with
#   /proc/thread-self/fail-nth set to 1, 2, 3, ... until the write no longer
#   reaches the injected failure.  After each one, the first 100 bytes must
#   still be there, read at once and after sync and drop_caches.  The free
#   space holds 0x5a before, so clusters that were never written show it.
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

if what == "make":
    os.mkdir(f"{m}/d")
    os.setxattr(f"{m}/d", "system.ntfs_attrib_be", b"\0\0\x08\x10", follow_symlinks=False)
    for n in range(1, 120):
        with open(f"{m}/d/g{n}", "wb") as f:
            f.write(b"a" * 100)
    sys.exit()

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
for n in range(1, 120):
    p = f"{m}/d/g{n}"
    fd = os.open(p, os.O_RDWR)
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
    # Read before anything writes the page back, then from the disk.
    for when in "at once", "from disk":
        try:
            got = os.pread(fd, 100, 0)
        except OSError as e:
            got = e.strerror
        if got != b"a" * 100:
            lost += 1
            print(f"fail-nth {n}: read {when}, the first 100 bytes are gone: {got[:12]!r}")
            break
        drop()
    os.close(fd)
    if left > 1:
        break
# ntfsck reports the flags that ntfs-3g gives to resident compressed files.
for name in os.listdir(f"{m}/d"):
    if not os.stat(f"{m}/d/{name}").st_blocks:
        os.unlink(f"{m}/d/{name}")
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
		if [ "$part" = grow ]; then
			ntfs-3g -o rw,compression,streams_interface=windows $IMG "$M" || { fail "$tag ntfs-3g"; continue; }
			python3 /mnt/small.py "$M" make || fail "$tag make"
			umount "$M"
			# The test means nothing unless the files are compressed and resident.
			info=$("$NTFSINFO" -F /d/g1 $IMG 2>&1 | sed -n '/Dumping attribute [$]DATA/,/Dumping attribute [$][^D]/p')
			if ! grep -qE 'Resident:[[:space:]]*Yes' <<<"$info" || ! grep -qE 'Attribute flags:[[:space:]]*0x0001' <<<"$info"; then
				fail "$tag setup: /d/g1 is not a resident compressed file"
				echo "$info" | head -12
			fi
		fi
		mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
		if python3 /mnt/small.py "$M" "$part"; then echo "PASS: $tag"; else fail "$tag"; fi
		umount "$M"
		# An injected failure can hit the update of the directory entry, which
		# then keeps the old allocated size.  Nothing else may be wrong.
		log="$W/ntfsck-small-$part-c$cs.log"
		if "$NTFSCK" -n $IMG > "$log" 2>&1; then
			echo "PASS: ntfsck small-$part-c$cs"
		elif [ "$part" = grow ] && grep -q '^ *0 data-size mismatch' "$log" &&
		     [ "$(grep -c 'Fix it?' "$log")" = 1 ]; then
			echo "PASS: ntfsck small-$part-c$cs, but$(grep -o ' [0-9]* allocated-size mismatch' "$log")"
		else
			fail "ntfsck small-$part-c$cs"
			tail -6 "$log"
		fi
	done
done
rm -f $IMG
DMESG_IGNORE="${DMESG_IGNORE:+$DMESG_IGNORE|}FAULT_INJECTION" dmesg_check
echo "### done"
