# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): getdents64() into a buffer that
# is a mapping of a file in the directory being read.
#
# ntfs_readdir() copied the names to the user buffer with the mrec_lock of the
# directory held.  A page fault there takes the mmap_lock and reads the file,
# which takes the mrec_lock of that file.  fsync() of the file takes the two
# mrec_locks in the other order, so the two can deadlock.
#
# 1. order: one process does both, one after the other; lockdep reports the
#    cycle when the lock is held over the copy.
# 2. race: a second process fsyncs the file meanwhile, for $RACE_SECS seconds
#    (default 5); a reader stuck for 20 seconds is a deadlock.
# 3. listing: a directory of $FILES files (default 3000, long and short names)
#    read with buffers of 300 bytes to 256 KiB, read again from positions
#    returned as d_off, read with one call, read while the names that come next
#    are deleted, and while the names returned are.
# 4. hidden: a directory where most files are hidden, mounted with nohidden,
#    lists only the others, however large the buffer is.
# 5. unsorted: in a damaged index, where a third of the names are the same, one
#    call with a large buffer ends. It may return some of these names again, as
#    a lookup of the name to continue from can find an earlier one, but not
#    go round until the buffer is full.  Reading it with small buffers ends
#    too.  Directories of three files with their entries in each order that is
#    not sorted, such as b, c, a (Baolin Liu), are read with room for one, two
#    or all names, also with a change between the calls: a listing that has a
#    name twice or lacks one ends in EIO.
# Then ntfsck -n and a dmesg check.  STEPS runs only some of them.
#
# Example:
#   CLUSTERS=4096 tests/run_guest_script.sh BUILD WORK tests/ntfs_readdir_user_buffer.sh
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/readdir.img
cat > /mnt/readdir.py <<'PY'
import ctypes, mmap, os, struct, sys, time
mnt, what = sys.argv[1], sys.argv[2]
libc = ctypes.CDLL(None, use_errno=True)
libc.syscall.restype = ctypes.c_long


def getdents(fd, addr, size):
    n = libc.syscall(217, ctypes.c_int(fd), ctypes.c_void_p(addr), ctypes.c_size_t(size))
    if n < 0:
        raise OSError(ctypes.get_errno(), "getdents64")
    return n


def parse(raw):
    i, out = 0, []
    while i < len(raw):
        ino, off, reclen, typ = struct.unpack_from("<QqHB", raw, i)
        if not reclen:
            raise SystemExit(f"FAIL: empty entry at {i} of {len(raw)}")
        out.append((raw[i + 19:i + reclen].split(b"\0")[0].decode(), off, typ, ino))
        i += reclen
    return out


def listing(d, size, start=0, hook=None):
    buf = ctypes.create_string_buffer(size)
    fd = os.open(d, os.O_RDONLY | os.O_DIRECTORY)
    if start:
        os.lseek(fd, start, os.SEEK_SET)
    out = []
    while True:
        n = getdents(fd, ctypes.addressof(buf), size)
        if not n:
            break
        ents = parse(buf.raw[:n])
        out += ents
        if hook:
            hook(ents)
    os.close(fd)
    return out


d = f"{mnt}/dir"
if what in ("order", "race"):
    os.makedirs(d, exist_ok=True)
    for i in range(20):
        open(f"{d}/f{i}", "w").close()
    fd = os.open(f"{d}/buffer", os.O_RDWR | os.O_CREAT, 0o644)
    os.pwrite(fd, b"x" * 600, 0)    # resident, its data is read under its mrec_lock
    os.fsync(fd)
    pid = 0
    secs = float(sys.argv[3]) if what == "race" else 0
    if what == "race":
        pid = os.fork()
    end = time.time() + secs
    if what == "race" and pid == 0:
        i = 0
        while time.time() < end:
            i += 1
            os.utime(f"{d}/buffer", (i, i))
            os.pwrite(fd, b"%8d" % i, 592)
            os.fsync(fd)
        os._exit(0)
    n = 0
    while True:
        n += 1
        os.fsync(fd)
        os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
        m = mmap.mmap(fd, 600)
        addr = ctypes.addressof(ctypes.c_char.from_buffer(m))
        dfd = os.open(d, os.O_RDONLY | os.O_DIRECTORY)
        got = getdents(dfd, addr, 560)
        names = [e[0] for e in parse(bytes(m[:got]))]
        os.close(dfd)
        if names[:2] != [".", ".."] or len(names) < 5:
            print(f"FAIL: {what}: read {names}")
            break
        if time.time() >= end:
            break
    os.pwrite(fd, b"y", 0)
    os.utime(f"{d}/buffer", (1, 1))
    os.fsync(fd)
    if pid:
        os.waitpid(pid, 0)
    print(f"{what}: {n} rounds")
    sys.exit()

files, bad = int(sys.argv[3]), 0
ORDERS = "acb", "bac", "bca", "cab", "cba"
if what == "damage":
    # Give the entries of the second third of n00000, n00001, ... one name.
    same, done = f"n{files // 3:05d}".encode("utf-16-le"), 0
    with open(mnt, "r+b") as f:
        img = mmap.mmap(f.fileno(), 0)
        pos = img.find(b"INDX")
        while pos >= 0:
            uo, uc = struct.unpack_from("<HH", img, pos + 4)
            size = (uc - 1) * 512
            if pos % 512 or not 512 <= size <= 65536 or pos + size > len(img):
                pos = img.find(b"INDX", pos + 1)
                continue
            b = bytearray(img[pos:pos + size])
            for i in range(1, uc):    # undo the fixups
                b[i * 512 - 2:i * 512] = b[uo + 2 * i:uo + 2 * i + 2]
            ent, end = (0x18 + v for v in struct.unpack_from("<II", b, 0x18))
            while ent + 0x52 <= end and not b[ent + 12] & 2:
                nlen = b[ent + 0x50]
                name = bytes(b[ent + 0x52:ent + 0x52 + 2 * nlen]).decode("utf-16-le")
                if nlen == 6 and name[0] == "n" and files // 3 < int(name[1:]) < 2 * files // 3:
                    b[ent + 0x52:ent + 0x5e] = same
                    done += 1
                ent += struct.unpack_from("<H", b, ent + 8)[0]
            for i in range(1, uc):    # and do them again
                b[uo + 2 * i:uo + 2 * i + 2] = b[i * 512 - 2:i * 512]
                b[i * 512 - 2:i * 512] = b[uo:uo + 2]
            img[pos:pos + size] = bytes(b)
            pos = img.find(b"INDX", pos + size)
        # Put the entries a, b, c of the small directories into other orders.
        small, pos = 0, img.find(b"FILE")
        while pos >= 0:
            uo, uc = struct.unpack_from("<HH", img, pos + 4)
            size = (uc - 1) * 512
            if pos % 512 or size not in (1024, 4096) or pos + size > len(img):
                pos = img.find(b"FILE", pos + 1)
                continue
            b = bytearray(img[pos:pos + size])
            for i in range(1, uc):
                b[i * 512 - 2:i * 512] = b[uo + 2 * i:uo + 2 * i + 2]
            at, = struct.unpack_from("<H", b, 0x14)
            while at + 8 <= size:
                typ, alen = struct.unpack_from("<II", b, at)
                if typ == 0xffffffff or not alen:
                    break
                if typ == 0x90 and not b[at + 8]:
                    root = at + struct.unpack_from("<H", b, at + 0x14)[0] + 0x10
                    ent, end = (root + v for v in struct.unpack_from("<II", b, root))
                    names = []
                    while ent + 0x54 <= end and not b[ent + 12] & 2:
                        names.append((ent + 0x52, b[ent + 0x50], bytes(b[ent + 0x52:ent + 0x54])))
                        ent += struct.unpack_from("<H", b, ent + 8)[0]
                    if [(n, c) for _, n, c in names] == [(1, b"a\0"), (1, b"b\0"), (1, b"c\0")]:
                        for (ofs, _, _), c in zip(names, ORDERS[small % len(ORDERS)]):
                            b[ofs:ofs + 1] = c.encode()
                        small += 1
                at += alen
            for i in range(1, uc):
                b[uo + 2 * i:uo + 2 * i + 2] = b[i * 512 - 2:i * 512]
                b[i * 512 - 2:i * 512] = b[uo:uo + 2]
            img[pos:pos + size] = bytes(b)
            pos = img.find(b"FILE", pos + size)
    print(f"damage: {done} names changed, {small} small directories")
    sys.exit(done < files // 4 or small != len(ORDERS))
if what in ("fill", "unsorted"):
    d = f"{mnt}/unsorted"
    if what == "fill":
        os.mkdir(d)
        for i in range(files):
            open(f"{d}/n{i:05d}", "w").close()
        for i in range(len(ORDERS)):
            os.mkdir(f"{mnt}/small{i}")
            for n in "abc":
                open(f"{mnt}/small{i}/{n}", "w").close()
        sys.exit()
    size = 1 << 21
    buf = ctypes.create_string_buffer(size)
    fd = os.open(d, os.O_RDONLY | os.O_DIRECTORY)
    n = getdents(fd, ctypes.addressof(buf), size)    # before buf.raw copies the buffer
    got = parse(buf.raw[:n])
    if len(got) > 2 * files or len(got) < files // 3:
        print(f"FAIL: one call returned {len(got)} names, the index has {files + 2}")
    print(f"unsorted: {len(got)} names")
    runs = [(d, (size,), files) for size in (300, 4096, 32768)]
    runs += [(f"{mnt}/small{i}", sizes, 3) for i in range(len(ORDERS))
             for sizes in ((56,), (72,), (4096,), (56, 4096), (72, 4096), (72, 24, 4096), (56, 56, 4096))]
    for d, sizes, count in runs:    # the last size is for all further calls
        fd, got, end, call = os.open(d, os.O_RDONLY | os.O_DIRECTORY), [], "no end", 0
        while len(got) <= 2 * count + 2:
            try:
                n = getdents(fd, ctypes.addressof(buf), sizes[min(call, len(sizes) - 1)])
            except OSError as e:
                end = os.strerror(e.errno)
                break
            call += 1
            if not n:
                end = "end"
                break
            got += [e[0] for e in parse(ctypes.string_at(buf, n))]
        os.close(fd)
        ok = end != "no end"
        if count == 3:
            ok = ok and (len(got) == len(set(got)) == 5 or end == os.strerror(5))
            order = ORDERS[int(d[-1])]
        print(f"{'' if ok else 'FAIL: '}{order if count == 3 else os.path.basename(d)}, buffers {sizes}: "
              f"{len(got)} names, then {end}{': ' + ' '.join(got) if count == 3 else ''}")
    sys.exit()
if what in ("hide", "hidden"):
    d = f"{mnt}/hidden"
    # hide_dot_files hides the names with a leading dot, "!" sorts before them.
    shown = [f"!{i}" for i in range(20)] + [f"a{i}" for i in range(200)]
    if what == "hide":
        os.mkdir(d)
        for n in shown + [f".{i:05d}" for i in range(files)]:
            open(f"{d}/{n}", "w").close()
        sys.exit()
    first = None
    for size in 1000, 32768, 1 << 21:
        got = listing(d, size)
        if sorted(e[0] for e in got) != sorted([".", "..", *shown]) or got != (first or got):
            print(f"FAIL: buffer {size}: {len(got)} names, {len(shown) + 2} expected, or other positions")
            bad += 1
        first = first or got
    # Stop at every name once, also right before the hidden ones, then go on
    # from each position with lseek().
    for size in range(120, 1000, 24):
        if listing(d, size) != first:
            print(f"FAIL: buffer {size}: other names or positions than with 1000 bytes")
            bad += 1
    for i in range(len(first)):
        got = [e[0] for e in listing(d, 4096, first[i][1])]
        if got != [e[0] for e in first[i + 1:]]:
            print(f"FAIL: from the position of {first[i][0]}: {got[:3]}..., {len(first) - i - 1} names expected")
            bad += 1
            break
    print(f"hidden: {bad} bad")
    sys.exit()
d = f"{mnt}/list"
os.makedirs(d, exist_ok=True)
want = {".": 4, "..": 4}
for i in range(files):
    name = f"{i:05d}" + "n" * (i * 37 % 200 if i % 5 == 0 else i % 9)
    if i % 50 == 1:
        os.mkdir(f"{d}/{name}")
        want[name] = 4
    elif i % 50 == 2:
        os.symlink("target", f"{d}/{name}")
        want[name] = 10
    else:
        open(f"{d}/{name}", "w").close()
        want[name] = 8
full = None
for size in 300, 1000, 4096, 32768, 262144:
    t = time.time()
    got = listing(d, size)
    t = time.time() - t
    names = [e[0] for e in got]
    types = {e[0]: e[2] for e in got}
    if len(names) != len(set(names)) or types != want:
        print(f"FAIL: buffer {size}: {len(names)} names, {len(set(names))} distinct, {len(want)} expected, "
              f"{sum(types.get(k) != v for k, v in want.items())} missing or of the wrong type")
        bad += 1
    if full is not None and got != full:
        print(f"FAIL: buffer {size}: entries or positions differ from those of the first run")
        bad += 1
    full = full or got
    print(f"buffer {size}: {t * 1000:.0f} ms")
# In-kernel callers such as ksmbd call iterate_dir() once and expect it to go on
# until they stop it, so one call has to fill a buffer of any size.
size = 1 << 21
buf = ctypes.create_string_buffer(size)
fd = os.open(d, os.O_RDONLY | os.O_DIRECTORY)
n = getdents(fd, ctypes.addressof(buf), size)    # before buf.raw copies the buffer
got = parse(buf.raw[:n])
if got != full:
    print(f"FAIL: one call with a large buffer: {len(got)} entries, {len(full)} expected")
    bad += 1
os.close(fd)
for i in range(1, len(full), max(1, len(full) // 40)):
    for size in 1000, 32768:
        got = listing(d, size, full[i - 1][1])
        if got != full[i:]:
            print(f"FAIL: from position {full[i - 1][1]}, buffer {size}: {len(got)} entries, {len(full) - i} expected")
            bad += 1
seen = []


def drop(ents):
    for name, _, typ, _ in ents:
        seen.append(name)
        if name[0] != ".":
            (os.rmdir if typ == 4 else os.unlink)(f"{d}/{name}")


# Another process deletes the names that the next read would start with.
ndel = 0


def drop_next(ents):
    global ndel
    at = next((i for i, e in enumerate(full) if e[0] == ents[-1][0]), len(full))
    if ndel < 40:
        nxt = full[at + 1:at + 1 + ndel % 3 + 1]
        drop(nxt)
        ndel += 1
        gone.update(e[0] for e in nxt)


gone = set()
got = [e[0] for e in listing(d, 1000, hook=drop_next)]
rest = [e[0] for e in full if e[0] not in gone]
if got != rest:
    print(f"FAIL: read {len(got)} names, {len(rest)} expected, with {len(gone)} deleted right before they were read")
    bad += 1
for name in gone:
    del want[name]
seen = []
# Delete the names of each buffer before the next one is read.
listing(d, 1000, hook=drop)
if sorted(seen) != sorted(want):
    print(f"FAIL: read {len(seen)} names while deleting them, {len(want)} expected")
    bad += 1
left = len(os.listdir(d))
if left:
    print(f"FAIL: {left} names left after deleting them all")
    bad += 1
print(f"listing: {bad} bad")
PY
stuck=
for cs in $CLUSTERS; do
	tag="readdir user buffer c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 256M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	for step in ${STEPS:-order race listing}; do
		[[ $step != hidden && $step != unsorted ]] || continue
		case $step in
		race) arg=${RACE_SECS:-5} ;;
		*) arg=${FILES:-3000} ;;
		esac
		python3 /mnt/readdir.py "$M" "$step" "$arg" > /mnt/readdir.out 2>&1 &
		pid=$!
		for _ in $(seq 600); do
			kill -0 $pid 2>/dev/null || break
			sleep 0.1
		done
		cat /mnt/readdir.out
		if kill -0 $pid 2>/dev/null; then
			fail "$tag $step: stuck"
			head -20 /proc/$pid/stack
			stuck=1
			break
		fi
		wait $pid
		rc=$?
		# a step that was killed prints no FAIL
		if [ $rc != 0 ] || grep -qE 'FAIL|Error' /mnt/readdir.out ||
			! grep -q "^$step: " /mnt/readdir.out; then
			fail "$tag $step"
		else
			echo "PASS: $tag $step"
		fi
	done
	[ -z "$stuck" ] || break
	umount "$M"
	if [[ " ${STEPS:-hidden} " == *" hidden "* ]]; then
		mount -i -t ntfs -o loop,hide_dot_files $IMG "$M" &&
			python3 /mnt/readdir.py "$M" hide "${FILES:-3000}" && umount "$M" &&
			mount -i -t ntfs -o loop,nohidden $IMG "$M" &&
			python3 /mnt/readdir.py "$M" hidden "${FILES:-3000}" > /mnt/readdir.out 2>&1
		rc=$?
		cat /mnt/readdir.out
		if [ $rc != 0 ] || grep -qE 'FAIL|Error' /mnt/readdir.out; then
			fail "$tag hidden"
		else
			echo "PASS: $tag hidden"
		fi
		umount "$M"
	fi
	run_ntfsck $IMG "readdir-user-buffer-c$cs"
	if [[ " ${STEPS:-unsorted} " == *" unsorted "* ]]; then
		rm -f $IMG; truncate -s 256M $IMG
		mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 &&
			mount -i -t ntfs -o loop $IMG "$M" &&
			python3 /mnt/readdir.py "$M" fill "${FILES:-3000}" && umount "$M" &&
			python3 /mnt/readdir.py $IMG damage "${FILES:-3000}" &&
			mount -i -t ntfs -o loop,ro $IMG "$M" &&
			timeout 60 python3 /mnt/readdir.py "$M" unsorted "${FILES:-3000}" > /mnt/readdir.out 2>&1
		rc=$?
		cat /mnt/readdir.out
		if [ $rc != 0 ] || grep -qE 'FAIL|Error' /mnt/readdir.out; then
			fail "$tag unsorted"
		else
			echo "PASS: $tag unsorted"
		fi
		umount "$M"
	fi
done
dmesg_check
echo "### done"
if [ -n "$stuck" ]; then
	# The hung tasks would keep the VM from powering off until its timeout.
	sleep 2
	echo b > /proc/sysrq-trigger
fi
