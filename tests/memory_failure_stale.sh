# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a memory error in a dirty page of
# a new cluster must not show what the cluster held before. The free space is
# filled with 0xee first. Write one cluster larger than a page, then drop its
# third page with madvise(MADV_HWPOISON), sync, and read it from disk.
#   delalloc   nothing of the cluster is allocated at the time of the error
#   allocated  its first page was written back, so the cluster is allocated and
#              the other pages are still dirty. No kernel so far handles this,
#              ntfs-next neither, so old data there is KNOWN, not a failure.
# Needs CONFIG_MEMORY_FAILURE.
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/hwp.img
cat > /mnt/hwp.py <<'PY'
import ctypes, mmap, os, sys
libc = ctypes.CDLL(None, use_errno=True)
libc.sync_file_range.argtypes = [ctypes.c_int, ctypes.c_longlong, ctypes.c_longlong, ctypes.c_uint]
f, cs, how = sys.argv[1], int(sys.argv[2]), sys.argv[3]
fd = os.open(f, os.O_RDWR | os.O_CREAT, 0o644)
os.pwrite(fd, b"a" * cs, 0)
if how == "allocated" and libc.sync_file_range(fd, 0, 4096, 7):
    sys.exit("FAIL sync_file_range")
libc.madvise.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
pid = os.fork()         # the kernel kills the process that has the bad page
if pid == 0:
    m = mmap.mmap(fd, cs)
    m[2 * 4096]
    addr = ctypes.addressof(ctypes.c_char.from_buffer(m)) + 2 * 4096
    if libc.madvise(addr, 4096, 100):
        print("madvise: " + os.strerror(ctypes.get_errno()), flush=True)
        os._exit(1)
    os._exit(0)
status = os.waitpid(pid, 0)[1]
if status and not os.WIFSIGNALED(status):
    sys.exit("FAIL no memory error injected")
for _ in range(2):      # the first one reports the lost page
    try:
        os.fsync(fd)
    except OSError:
        pass
os.sync()
with open("/proc/sys/vm/drop_caches", "w") as d:
    d.write("3")
got = os.pread(fd, cs, 0)
old = got.count(0xee)
print(f"{how}: {old} old bytes, {got.count(0)} zeroes, {got.count(ord('a'))} of the data")
os._exit(3 if old else 0)
PY
for cs in $CLUSTERS; do
	[ "$cs" -ge 16384 ] || continue
	for how in delalloc allocated; do
		tag="memory failure stale c$cs $how"
		mark "$tag"
		rm -f $IMG; head -c 64M /dev/zero | tr '\0' '\356' > $IMG
		mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
		mount_drv ntfs $IMG || { fail "$tag mount"; continue; }
		python3 /mnt/hwp.py "$M/f" "$cs" $how; rc=$?
		case $how.$rc in
		*.0) echo "PASS: $tag" ;;
		allocated.3) echo "KNOWN: $tag shows old data" ;;
		*) fail "$tag" ;;
		esac
		umount "$M"
	done
done
rm -f $IMG
DMESG_IGNORE="${DMESG_IGNORE:+$DMESG_IGNORE|}Memory failure" dmesg_check
echo "### done"
