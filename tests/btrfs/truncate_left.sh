#!/bin/bash
# truncate_left.sh: a 64 KiB file with its first 8 KiB dirty is truncated to 20000
# bytes with an allocation failure injected at the 1st, 2nd, ... allocation. If
# the truncate fails and leaves the new size, then
#   extend   extend the file to 64 KiB again,
#   fresh    the same, for a new file whose writeback has just started,
#   write    write one block at 48 KiB,
#   append   write from 20000 to 64 KiB,
#   evict    drop the inode from memory, and then append like that,
#   closed   write the first 8 KiB, close the file, sync, and drop the inode from
#            memory: the size must stay 20000,
#   path     truncate by path with the file closed, drop the inode from memory and
#            extend the file,
#   otrunc   the same with open(O_RDONLY | O_TRUNC), so to 0 bytes,
#   falloc   fallocate() the first 64 KiB (this one truncates to 16384 bytes: the
#            write of a partial last block splits the old extent at EOF),
#   partial  extend the file to 32 KiB, drop the inode from memory, fsync the
#            file and use a copy of the device taken then, as after a crash,
#   crash    sync with the file still open, and use a copy of the device taken
#            then: whatever size the file has there, extend it from that,
#   crash0   the same for open(O_RDWR | O_TRUNC), with the writeback of the first
#            8 KiB on its way,
#   fsync    fsync the file, which fails to allocate too, and use a copy of the
#            device taken then: if fsync works, the new size must be there (this
#            one truncates to 16384 bytes),
#   rename   rename the file, fsync another one and use a copy of the device
#            taken then (also after a truncate that works, or that drops all
#            extents and fails after that, where every kernel so far can bring
#            back old data: reported as KNOWN),
#   encoded  put 1000 bytes at the start with BTRFS_IOC_ENCODED_WRITE and go on
#            like crash (this one truncates to 1000 bytes),
#   punch    punch a hole from 24 KiB to 64 KiB with the file still open and go on
#            like crash: a size on disk past the hole needs a hole item there,
#   freeze   freeze the filesystem and close the file, which must not wait for
#            the thaw, then go on like extend, or
#   send     make the subvolume read-only with the file still open and send it:
#            that must fail or send what a remount shows,
# and mount again: the bytes past the new size must be zeroes (but for what was
# written) and "btrfs check" must find nothing.
#
#   truncate_left.sh SCRATCH_DIR
#
# Environment: FROM, the first allocation to fail (default 1); HOW, a
# comma-separated list of the ways above (default all).
#
# Example:
#   truncate_left.sh /mnt/t6
set -u
case "${1:-}" in -h|--help|"") sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0;; esac
W=$1; mkdir -p "$W/mnt"
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug
for d in failslab fail_page_alloc; do
	echo N > /sys/kernel/debug/$d/ignore-gfp-wait
	echo 0 > /sys/kernel/debug/$d/verbose
done
echo 0 > /sys/kernel/debug/fail_page_alloc/min-order
echo "=== L"
python3 - "$W" <<'PY'
import ctypes, fcntl, os, struct, subprocess, sys, threading, zlib
libc = ctypes.CDLL(None)
W = sys.argv[1]
img, m = f"{W}/l.img", f"{W}/mnt"
OLD = 65536
data = bytes(i // 4096 + 1 for i in range(OLD))


def sh(cmd):
    return subprocess.run(cmd, shell=True, capture_output=True, text=True)


def clear(nth):
    try:
        os.write(nth, b"0")
    except OSError:
        os.write(nth, b"0")


res, hit = {}, {}
for feat in "no-holes", "^no-holes":
    for how in os.environ.get("HOW", "extend,fresh,write,append,evict,closed,path,otrunc,falloc,partial,crash,crash0,fsync,rename,encoded,punch,freeze,send").split(","):
        NEW = {"falloc": 16384, "fsync": 16384, "encoded": 1000, "otrunc": 0, "crash0": 0}.get(how, 20000)
        for n in range(int(os.environ.get("FROM", 1)), 200):
            sh(f"umount {m}; rm -f {img}; truncate -s 1G {img}; mkfs.btrfs -q -f -O {feat} {img}; mount -o loop {img} {m}")
            if not os.path.ismount(m):
                sys.exit("BAD L cannot mount btrfs")
            sub = m
            if how == "send":
                sub = f"{m}/s"
                sh(f"btrfs subvolume create {sub}")
            fd = os.open(f"{sub}/f", os.O_RDWR | os.O_CREAT, 0o644)
            os.pwrite(fd, data, 0)
            if how == "fresh":
                libc.sync_file_range(fd, ctypes.c_long(0), ctypes.c_long(0), 2)
            else:
                os.fsync(fd)
                if how not in ("fsync", "rename"):
                    os.pwrite(fd, data[:8192], 0)
            if how == "fsync":
                os.sync()    # so that fsync finds nothing to do for the inode
            if how == "rename":
                os.sync()    # the first fsync commits, this one logs the extents
                os.pwrite(fd, data, 0)
                os.fsync(fd)
            if how == "partial":
                os.sync()    # commit, so that a log replay finds the old extent
                os.pwrite(fd, data[:8192], 0)
            if how in ("path", "otrunc"):
                os.close(fd)
                fd = -1
            if how == "crash0":
                libc.sync_file_range(fd, ctypes.c_long(0), ctypes.c_long(0), 2)
            nth = os.open("/proc/thread-self/fail-nth", os.O_RDWR)
            err = 0
            os.write(nth, str(n).encode())
            try:
                if how == "path":
                    os.truncate(f"{m}/f", NEW)
                elif how == "otrunc":
                    fd = os.open(f"{m}/f", os.O_RDONLY | os.O_TRUNC)
                elif how == "crash0":
                    os.close(os.open(f"{m}/f", os.O_RDWR | os.O_TRUNC))
                else:
                    os.ftruncate(fd, NEW)
            except OSError as e:
                err = e.errno
            left = os.pread(nth, 16, 0).strip(b"\0\n").decode()
            clear(nth)
            os.close(nth)
            hit[left == "0"] = hit.get(left == "0", 0) + 1
            if left != "0":
                if fd >= 0:
                    os.close(fd)
                break
            if os.statvfs(m).f_flag & os.ST_RDONLY:
                kind = "aborted"
            elif not err and not (how == "rename" and n == 1):
                kind = "ok"
            else:
                size = os.stat(f"{sub}/f").st_size
                kind = f"errno {err}, size {size}" if err else "KNOWN truncate worked"
                if how == "rename" and err and os.stat(f"{sub}/f").st_blocks * 512 <= -(-NEW // 4096) * 4096:
                    # no extents left: writing the inode failed after the truncate
                    kind = f"KNOWN truncate worked, then errno {err}"
                want = data[:size]
                name = f"{m}/f"
                if how in ("crash", "crash0", "fsync", "rename", "encoded", "punch"):
                    durable = punched = False
                    if how == "fsync":
                        nth = os.open("/proc/thread-self/fail-nth", os.O_RDWR)
                        os.write(nth, b"1")
                        try:
                            os.fsync(fd)
                            durable = True
                        except OSError:
                            kind += ", fsync fails"
                        clear(nth)
                        os.close(nth)
                    elif how == "rename":
                        name = f"{m}/g"
                        os.rename(f"{m}/f", name)
                        other = os.open(f"{m}/h", os.O_RDWR | os.O_CREAT, 0o644)
                        os.pwrite(other, b"h", 0)
                        os.fsync(other)
                        os.close(other)
                    elif how == "encoded":
                        z = zlib.compress(data[:1000])
                        buf = ctypes.create_string_buffer(z, len(z))
                        iov = ctypes.create_string_buffer(struct.pack("QQ", ctypes.addressof(buf), len(z)))
                        arg = struct.pack("QQqQQQQII64x", ctypes.addressof(iov), 1, 0, 0, 1000, 1000, 0, 1, 0)
                        try:
                            fcntl.ioctl(fd, 0x40809440, arg)
                        except OSError as e:
                            kind += f", encoded write errno {e.errno}"
                    elif how == "punch":    # PUNCH_HOLE | KEEP_SIZE
                        off, length = ctypes.c_long(24576), ctypes.c_long(OLD - 24576)
                        punched = libc.fallocate(fd, 3, off, length) == 0
                        kind += "" if punched else ", punch fails"
                    if how not in ("fsync", "rename"):
                        os.sync()
                    sh(f"cp --sparse=always {img} {img}.crash")
                    os.close(fd)
                    sh(f"umount {m}; mv {img}.crash {img}; mount -o loop {img} {m}")
                    if not os.path.exists(name):    # the rename is not on disk
                        name = f"{m}/f"
                    fd = os.open(name, os.O_RDWR)
                    size = os.fstat(fd).st_size
                    kind += f", {size} after the crash"
                    if durable and size != NEW:
                        kind += ", BAD fsync worked but the size is not there"
                    os.ftruncate(fd, OLD)
                    want = data[:size] + bytes(OLD - size)
                    if punched:
                        want = want[:24576] + bytes(OLD - 24576)
                elif how == "send":
                    sh(f"btrfs property set -ts {sub} ro true")
                    rc = sh(f"btrfs send -f {img}.send {sub}").returncode
                    os.close(fd)
                    sh(f"umount {m}; mount -o loop {img} {m}; mkdir {m}/r")
                    kind += ", send fails" if rc else ", sent"
                    if not rc:
                        sh(f"btrfs receive -f {img}.send {m}/r")
                        got = [open(f"{d}/f", "rb").read() for d in (sub, f"{m}/r/s")]
                        if got[0] != got[1]:
                            kind += f", BAD {sum(a != b for a, b in zip(*got))} bytes differ in what was sent"
                    name = f"{sub}/f"
                    fd = os.open(name, os.O_RDONLY)
                    want = data[:os.fstat(fd).st_size]
                elif size == NEW and how in ("extend", "fresh", "freeze"):
                    if how == "freeze":
                        if sh(f"fsfreeze -f {m}").returncode:
                            sys.exit("BAD L cannot freeze btrfs")
                        t = threading.Thread(target=os.close, args=(fd,))
                        t.start()
                        t.join(3)
                        if t.is_alive():
                            kind += ", BAD close waits for the thaw"
                        sh(f"fsfreeze -u {m}")
                        t.join()
                        fd = os.open(f"{m}/f", os.O_RDWR)
                    os.ftruncate(fd, OLD)
                    want = data[:NEW] + bytes(OLD - NEW)
                elif size == NEW and how == "falloc":
                    os.posix_fallocate(fd, 0, OLD)
                    want = data[:NEW] + bytes(OLD - NEW)
                elif size == NEW and how in ("append", "evict"):
                    if how == "evict":
                        libc.sync_file_range(fd, ctypes.c_long(0), ctypes.c_long(0), 7)
                        os.close(fd)
                        os.sync()
                        sh("for i in 1 2 3; do echo 3 > /proc/sys/vm/drop_caches; done")
                        fd = os.open(f"{m}/f", os.O_RDWR)
                    os.pwrite(fd, b"\xee" * (OLD - NEW), NEW)
                    want = data[:NEW] + b"\xee" * (OLD - NEW)
                elif how in ("path", "otrunc"):
                    os.sync()
                    sh("for i in 1 2 3; do echo 3 > /proc/sys/vm/drop_caches; done")
                    fd = os.open(f"{m}/f", os.O_RDWR)
                    os.ftruncate(fd, OLD)
                    want = data[:size] + bytes(OLD - size)
                elif how == "closed":
                    os.pwrite(fd, data[:8192], 0)
                    os.close(fd)
                    os.sync()
                    sh("for i in 1 2 3; do echo 3 > /proc/sys/vm/drop_caches; done")
                    fd = os.open(f"{m}/f", os.O_RDWR)
                elif size == NEW and how == "partial":
                    os.ftruncate(fd, 32768)
                    want = data[:NEW] + bytes(32768 - NEW)
                    # An inode with dirty folios is not dropped. Write them
                    # back without an fsync, which would log the inode.
                    libc.sync_file_range(fd, ctypes.c_long(0), ctypes.c_long(0), 7)
                    os.close(fd)
                    sh("for i in 1 2 3; do echo 3 > /proc/sys/vm/drop_caches; done")
                    fd = os.open(f"{m}/f", os.O_RDWR)
                elif size == NEW:
                    os.pwrite(fd, b"\xee" * 4096, 49152)
                    want = data[:NEW] + bytes(49152 - NEW) + b"\xee" * 4096
                try:
                    os.fsync(fd)
                except OSError:
                    os.fsync(fd)
                os.close(fd)
                fd = -1
                if how == "partial":
                    sh(f"cp --sparse=always {img} {img}.crash; umount {m}; mv {img}.crash {img}; mount -o loop {img} {m}")
                else:
                    sh(f"umount {m}; mount -o loop {img} {m}")
                got = open(name, "rb").read()
                end = min(-(-NEW // 4096) * 4096, size)
                if "after the crash" in kind and got[NEW:end] == bytes(max(end - NEW, 0)):
                    # the truncate can have written its last block already
                    want = want[:NEW] + got[NEW:end] + want[max(end, NEW):]
                if got != want:
                    kind += f", BAD {sum(a != b for a, b in zip(got, want))} bytes of old data after a mount"
                sh(f"umount {m}")
                r = sh(f"btrfs check {img}")
                if r.returncode:
                    kind += ", check: " + "; ".join(l.strip() for l in (r.stdout + r.stderr).split("\n") if "errors" in l and "inode" in l)
            if fd >= 0:
                os.close(fd)
            key = (feat, how, kind)
            res[key] = res.get(key, []) + [n]
sh(f"umount {m}")
bad = 0
for (feat, how, kind), ns in res.items():
    b = ("BAD" in kind or "check:" in kind) and not kind.startswith("KNOWN")
    bad += b * len(ns)
    print(f"{'BAD' if b else 'RESULT'} L {feat} {how}: {kind} (nth {ns})")
print(f"RESULT L: bad={bad}, failure reached: {hit}")
PY
echo "=== end"
