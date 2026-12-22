# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): reading a directory whose index
# has a damaged block reports an error.
#
# ntfs_readdir() returned 0 when it could not read an index block, so the
# directory looked shorter than it is, or empty, with nothing but a line in the
# kernel log. "rm -r" or a backup then goes on without the missing names.
#
# Fill a directory with $FILES names (default 3000). Then, for the first, the
# middle and the last leaf block of its index and for every block above them,
# clear the block's magic, mount the volume read-only and list the directory
# with small and large buffers. The listing has to end in EIO, and may not
# return a name twice. Then take all names out of a leaf in the middle: the
# listing has every other name and no error.  Last, link 23 blocks so that each
# points to the next one twice, with names that are not shown: the listing has
# to end in EIO at once, and not after four million visits of the last block.
# Two more: every entry above the leaves points to the same leaf, first with its
# names and then with names that are not shown. These listings have to end soon,
# return no name for ever, and put at most one line for each in the log.
#
# Example:
#   CLUSTERS=4096 tests/run_guest_script.sh BUILD WORK tests/ntfs_readdir_error.sh
# shardable
. "$HARNESS/guest_lib.sh"
turn=4	# see my_turn()
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/rderr.img
cat > /mnt/rderr.py <<'PY'
import ctypes, mmap, os, struct, subprocess, sys, time
img, mnt, files = sys.argv[1], sys.argv[2], int(sys.argv[3])
libc = ctypes.CDLL(None, use_errno=True)
libc.syscall.restype = ctypes.c_long


def listing(d, size):
    """The names, and the error that ended the listing (0 for its end)."""
    buf = ctypes.create_string_buffer(size)
    fd = os.open(d, os.O_RDONLY | os.O_DIRECTORY)
    names = []
    try:
        while True:
            n = libc.syscall(217, ctypes.c_int(fd), buf, ctypes.c_size_t(size))
            if n <= 0:
                return names, ctypes.get_errno() if n else 0
            raw, i = buf.raw[:n], 0
            while i < n:
                reclen = struct.unpack_from("<H", raw, i + 16)[0]
                names.append(raw[i + 19:i + reclen].split(b"\0")[0].decode())
                i += reclen
    finally:
        os.close(fd)


def mount(opts):
    subprocess.run(["mount", "-i", "-t", "ntfs", "-o", opts, img, mnt], check=True)


mount("loop")
os.mkdir(f"{mnt}/d")
for i in range(files):
    open(f"{mnt}/d/n{i:05d}", "w").close()
subprocess.run(["umount", mnt], check=True)

# The blocks of the index of d hold its names; other directories are small.
leaves, nodes = [], []
with open(img, "r+b") as f:
    m = mmap.mmap(f.fileno(), 0)
    pos = m.find(b"INDX")
    while pos >= 0:
        if pos % 512 == 0:
            used, _, flags = struct.unpack_from("<IIB", m, pos + 0x1c)
            if m[pos:pos + 4096].find("n0".encode("utf-16-le")) >= 0:
                (nodes if flags & 1 else leaves).append(pos)
        pos = m.find(b"INDX", pos + 1)
    m.close()
print(f"index: {len(leaves)} leaves, {len(nodes)} nodes above them")
bad = 0
if len(leaves) < 10 or not nodes:
    print("FAIL: the index is not large enough")
    bad += 1
victims = [("leaf", p) for p in (leaves[0], leaves[len(leaves) // 2], leaves[-1])]
victims += [("node", p) for p in nodes]
for what, pos in [("nothing", None), *victims]:
    if pos is not None:
        with open(img, "r+b") as f:
            f.seek(pos)
            f.write(b"XXXX")
    mount("loop,ro")
    for size in 1000, 4096, 32768, 1 << 21:
        names, err = listing(f"{mnt}/d", size)
        dup = len(names) - len(set(names))
        if pos is None:
            ok = not err and len(names) == files + 2 and not dup
        else:
            ok = err == 5 and len(names) < files + 2 and not dup
        if not ok:
            bad += 1
        print(f"{'ok' if ok else 'FAIL'}: damaged {what} at {pos}, buffer {size}: "
              f"{len(names)} names, {dup} twice, error {err}")
    subprocess.run(["umount", mnt], check=True)
    if pos is not None:
        with open(img, "r+b") as f:
            f.seek(pos)
            f.write(b"INDX")

# An empty leaf: the end entry comes first, and the names after it are gone.
pos = leaves[len(leaves) // 2]
with open(img, "r+b") as f:
    f.seek(pos)
    old = f.read(4096)
    first, end = struct.unpack_from("<II", old, 0x18)
    lost, at = 0, 0x18 + first
    while not old[at + 12] & 2:
        lost += 1
        at += struct.unpack_from("<H", old, at + 8)[0]
    new = bytearray(old)
    struct.pack_into("<I", new, 0x1c, first + 16)
    struct.pack_into("<QHHI", new, 0x18 + first, 0, 16, 0, 2)
    f.seek(pos)
    f.write(new)
mount("loop,ro")
for size in 1000, 4096, 32768, 1 << 21:
    names, err = listing(f"{mnt}/d", size)
    ok = not err and len(names) == len(set(names)) == files + 2 - lost and lost
    bad += not ok
    print(f"{'ok' if ok else 'FAIL'}: empty leaf at {pos}, buffer {size}: {len(names)} names, "
          f"{files + 2 - lost} expected, error {err}")
subprocess.run(["umount", mnt], check=True)
with open(img, "r+b") as f:
    f.seek(pos)
    f.write(old)

def block(old, vcn, child):
    """@old with one entry and the end entry, both pointing to @child (or none)."""
    first = struct.unpack_from("<I", old, 0x18)[0]
    ent = bytearray(old[0x18 + first:0x18 + first + struct.unpack_from("<H", old, 0x20 + first)[0]])
    new = bytearray(old)
    if ent[12] & 1:
        raise SystemExit("FAIL: a leaf has a child")
    ent[0x10 + 0x41] = 2                            # a DOS name is not shown
    tail = struct.pack("<QHHI", 0, 16, 0, 2)
    if child is not None:
        ent += struct.pack("<Q", child)
        struct.pack_into("<HHH", ent, 8, len(ent), struct.unpack_from("<H", ent, 10)[0], 1)
        tail = struct.pack("<QHHIQ", 0, 24, 0, 3, child)
    body = bytes(ent) + tail
    new[0x18 + first:0x18 + first + len(body)] = body
    struct.pack_into("<I", new, 0x1c, first + len(body))
    new[0x24] = child is not None
    return new


def point_nodes(f, vcn):
    """Let every child pointer of the nodes go to block @vcn."""
    for node in nodes:
        n = bytearray(saved[node])
        at = 0x18 + struct.unpack_from("<I", n, 0x18)[0]
        while True:
            size, _, flags = struct.unpack_from("<HHH", n, at + 8)
            struct.pack_into("<Q", n, at + size - 8, vcn)
            if flags & 2:
                break
            at += size
        f.seek(node)
        f.write(n)


def log_lines():
    out = subprocess.run(["dmesg"], capture_output=True, text=True, errors="replace").stdout
    return sum("Index of directory inode" in line for line in out.split("\n"))


with open(img, "r+b") as f:
    saved = {}
    for p in (*leaves, *nodes):
        f.seek(p)
        saved[p] = f.read(4096)
    chain = leaves[:23]
    data = [saved[p] for p in chain]
    vcns = [struct.unpack_from("<Q", d, 0x10)[0] for d in data]
    for i, (p, d) in enumerate(zip(chain, data)):
        f.seek(p)
        f.write(block(d, vcns[i], vcns[i + 1] if i + 1 < len(chain) else None))
    point_nodes(f, vcns[0])
mount("loop,ro")
t = time.time()
names, err = listing(f"{mnt}/d", 32768)
t = time.time() - t
ok = err == 5 and t < 2
bad += not ok
print(f"{'ok' if ok else 'FAIL'}: 23 blocks linked twice: {len(names)} names, error {err}, {t:.2f} s")
subprocess.run(["umount", mnt], check=True)
with open(img, "r+b") as f:
    for p, d in saved.items():
        f.seek(p)
        f.write(d)
for hidden in False, True:
    p = leaves[len(leaves) // 2]
    shared = bytearray(saved[p])
    at = 0x18 + struct.unpack_from("<I", shared, 0x18)[0]
    inside = 0
    while not shared[at + 12] & 2:
        inside += 1
        if hidden:
            shared[at + 0x10 + 0x41] = 2
        at += struct.unpack_from("<H", shared, at + 8)[0]
    with open(img, "r+b") as f:
        f.seek(p)
        f.write(shared)
        point_nodes(f, struct.unpack_from("<Q", shared, 0x10)[0])
    mount("loop,ro")
    for size in 1000, 4096, 32768:
        before, t = log_lines(), time.time()
        names, err = listing(f"{mnt}/d", size)
        t = time.time() - t
        lines = log_lines() - before
        ok = t < 2 and lines <= 1 and err in (0, 5) and len(names) <= 2 * files
        bad += not ok
        print(f"{'ok' if ok else 'FAIL'}: one leaf of {inside} names{' that are hidden' if hidden else ''} "
              f"below all nodes, buffer {size}: {len(names)} names, {len(names) - len(set(names))} twice, "
              f"error {err}, {t:.2f} s, {lines} log lines")
    subprocess.run(["umount", mnt], check=True)
    with open(img, "r+b") as f:
        for q, d in saved.items():
            f.seek(q)
            f.write(d)
print(f"done: {bad} bad")
PY
for cs in $CLUSTERS; do
	tag="readdir error c$cs"
	my_turn || continue
	mark "$tag"
	rm -f $IMG; truncate -s 256M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	timeout 100 python3 /mnt/rderr.py $IMG "$M" "${FILES:-3000}" > /mnt/rderr.out 2>&1
	rc=$?
	cat /mnt/rderr.out
	if [ $rc != 0 ] || grep -q FAIL /mnt/rderr.out || ! grep -q '^done: ' /mnt/rderr.out; then
		fail "$tag"
	else
		echo "PASS: $tag"
	fi
	mountpoint -q "$M" && umount "$M"
	run_ntfsck $IMG "readdir-error-c$cs"
done
rm -f $IMG
dmesg_check
echo "### done"
