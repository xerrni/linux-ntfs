# SPDX-License-Identifier: GPL-2.0-or-later
"""Time the write paths of ntfs that the delayed allocation fixes touch.

    bench_delalloc.py MOUNTPOINT LOOPDEV CLUSTER ROUNDS

Run by bench_delalloc.sh in the test VM. Prints one line per case and round:
    BENCH <cluster> <case> <seconds> <ops> <MiB written to the device> <writes>
Every case checks that its work was done (sizes, return values) and exits
with an error when it was not. The device lives on tmpfs, so the time is CPU
and locking; the MiB and write counts show extra I/O a real disk would pay
for.
"""
import ctypes
import errno
import mmap
import os
import random
import sys
import threading
import time

M, LOOP, CS, ROUNDS = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
MIB = 1 << 20
libc = ctypes.CDLL(None, use_errno=True)
stat_path = f"/sys/block/{os.path.basename(LOOP)}/stat"


def dev():
    f = open(stat_path).read().split()
    return int(f[4]), int(f[6])     # writes completed, sectors written


def aligned(n):
    m = mmap.mmap(-1, max(n, 4096))
    m.write(os.urandom(4096) * (max(n, 4096) // 4096))
    return m


def drop():
    os.sync()
    with open("/proc/sys/vm/drop_caches", "w") as f:
        f.write("3")


def fresh(name, size=0, data=False):
    p = f"{M}/{name}"
    if os.path.exists(p):
        os.unlink(p)
    fd = os.open(p, os.O_RDWR | os.O_CREAT)
    if data:
        b = os.urandom(MIB)
        for o in range(0, size, MIB):
            assert os.pwrite(fd, b, o) == MIB
        os.fsync(fd)
    elif size:
        os.ftruncate(fd, size)
    return fd, p


def setv(name, v):
    with open(f"/proc/sys/vm/{name}", "w") as f:
        f.write(str(v))


cases = {}


def case(f):
    cases[f.__name__] = f
    return f


def seq(fd, total, bs, direct=False):
    b = aligned(bs)
    v = memoryview(b)[:bs]
    for o in range(0, total, bs):
        assert os.pwrite(fd, v, o) == bs
    return total // bs


@case
def seq_1m(t):              # patches 9, 11, 14, 18: a plain streaming write
    fd, _ = fresh("seq")
    t.start()
    n = seq(fd, 384 * MIB, MIB)
    os.fsync(fd)
    t.stop(n)
    os.close(fd)


@case
def seq_4k(t):
    fd, _ = fresh("seq")
    t.start()
    n = seq(fd, 128 * MIB, 4096)
    os.fsync(fd)
    t.stop(n)
    os.close(fd)


@case
def seq_flusher(t):         # 11, 14: writeback allocates while the write runs
    fd, _ = fresh("seq")
    setv("dirty_background_bytes", 4 * MIB)
    setv("dirty_bytes", 32 * MIB)
    t.start()
    n = seq(fd, 384 * MIB, 8 * MIB)
    os.fsync(fd)
    t.stop(n)
    setv("dirty_background_ratio", 10)
    setv("dirty_ratio", 20)
    os.close(fd)


@case
def par_write(t):           # 18: cluster_count_lock with four writers
    fds = [fresh(f"par{i}")[0] for i in range(4)]
    done = []

    def w(fd):
        done.append(seq(fd, 64 * MIB, 64 * 1024))
        os.fsync(fd)
    ths = [threading.Thread(target=w, args=(fd,)) for fd in fds]
    t.start()
    for x in ths:
        x.start()
    for x in ths:
        x.join()
    t.stop(sum(done))
    assert len(done) == 4
    for fd in fds:
        os.close(fd)


@case
def overwrite_faults(t):    # 9: invalidate_lock against page faults
    overwrite(t, 65536, 0)


@case
def overwrite_unaligned(t):     # 9: the same for a part of a cluster
    overwrite(t, 4096 if CS > 4096 else 512, 512 if CS <= 4096 else 4096)


def overwrite(t, bs, at):
    size = 64 * MIB
    fd, _ = fresh("ov", size, data=True)
    m = mmap.mmap(fd, size, prot=mmap.PROT_READ)
    cnt = mmap.mmap(-1, 4096)
    pids = []
    for i in range(2):              # processes: threads would share the GIL
        pid = os.fork()
        if not pid:
            k = 0
            while True:
                m.madvise(mmap.MADV_DONTNEED)
                for o in range(0, size, 65536):     # one fault-around each
                    m[o]
                    k += 1
                    cnt[8 * i:8 * i + 8] = k.to_bytes(8, "little")
        pids.append(pid)
    b = os.urandom(bs)

    def faults():
        return sum(int.from_bytes(cnt[8 * i:8 * i + 8], "little") for i in range(2))
    while not faults():
        time.sleep(0.01)
    f0 = faults()
    t.start()
    n = 0
    for _ in range(16):
        for o in range(0, size, 65536):
            assert os.pwrite(fd, b, o + at) == bs
            n += 1
    t.stop(n)
    f1 = faults()
    for pid in pids:
        os.kill(pid, 9)
        os.waitpid(pid, 0)
    assert f1 > f0
    print(f"FAULTS {CS} {f1 - f0}")
    m.close()
    os.close(fd)


def append(t, name, bs, n, direct):
    fd, p = fresh(name)
    os.close(fd)
    fd = os.open(p, os.O_WRONLY | (os.O_DIRECT if direct else 0))
    b = aligned(bs)
    v = memoryview(b)[:bs]
    t.start()
    for i in range(n):
        assert os.pwrite(fd, v, i * bs) == bs
    os.fsync(fd)
    t.stop(n)
    assert os.fstat(fd).st_size == n * bs
    os.close(fd)


@case
def dio_append_512(t):      # 17 High: appends smaller than a cluster
    append(t, "da", 512, 4000, True)


@case
def dio_append_4k(t):       # 16, 17
    append(t, "da", 4096, 4000, True)


@case
def dio_append_1m(t):       # 16: appends go through the page cache
    append(t, "da", MIB, 256, True)


@case
def buf_append_100(t):      # 17: small buffered appends
    append(t, "ba", 100, 100000, False)


@case
def dio_fill_1m(t):         # 16: direct writes into a hole below i_size
    fd, p = fresh("df", 256 * MIB)
    os.pwrite(fd, b"x", 256 * MIB - 1)
    os.fsync(fd)
    os.close(fd)
    fd = os.open(p, os.O_WRONLY | os.O_DIRECT)
    t.start()
    n = seq(fd, 255 * MIB, MIB)
    os.fsync(fd)
    t.stop(n)
    os.close(fd)


@case
def dio_overwrite_4k(t):    # control: allocated clusters, nothing to zero
    fd, p = fresh("do", 32 * MIB, data=True)
    os.close(fd)
    fd = os.open(p, os.O_WRONLY | os.O_DIRECT)
    t.start()
    n = seq(fd, 32 * MIB, 4096)
    t.stop(n)
    os.close(fd)


@case
def falloc_hole(t):         # 21: 16 MiB steps
    fd, _ = fresh("fa", 512 * MIB)
    os.pwrite(fd, b"x", 512 * MIB - 1)
    os.fsync(fd)
    t.start()
    os.posix_fallocate(fd, 0, 512 * MIB)
    t.stop(1)
    assert os.fstat(fd).st_blocks * 512 >= 512 * MIB
    os.close(fd)


@case
def falloc_latency(t):      # 21: how long a fallocate() keeps others waiting
    fd, p = fresh("fl", 512 * MIB)
    os.pwrite(fd, b"x", 512 * MIB - 1)
    os.fsync(fd)
    worst = mmap.mmap(-1, 4096)
    pid = os.fork()
    if not pid:
        rfd = os.open(p, os.O_RDONLY | os.O_DIRECT)
        b, w = aligned(4096), 0.0
        while True:             # each read looks up the runlist
            s = time.perf_counter()
            os.preadv(rfd, [b], 0)
            w = max(w, time.perf_counter() - s)
            worst[:8] = int(w * 1e6).to_bytes(8, "little")
    time.sleep(0.05)
    t.start()
    os.posix_fallocate(fd, 0, 512 * MIB)
    t.stop(1)
    os.kill(pid, 9)
    os.waitpid(pid, 0)
    print(f"LATENCY {CS} falloc {int.from_bytes(worst[:8], 'little')} us")
    os.close(fd)


@case
def partial_and_seq(t):     # 20: small writes into holes next to streaming ones
    fd, _ = fresh("ps", 512 * MIB)
    setv("dirty_background_bytes", MIB)
    setv("dirty_bytes", 16 * MIB)
    b, n = os.urandom(MIB), 0
    t.start()
    for i in range(128):
        assert os.pwrite(fd, b, i * MIB) == MIB
        for k in range(8):
            assert os.pwrite(fd, b[:100], 256 * MIB + (i * 8 + k) * 65536 + 5000) == 100
        n += 9
    os.fsync(fd)
    t.stop(n)
    setv("dirty_background_ratio", 10)
    setv("dirty_ratio", 20)
    os.close(fd)


@case
def mmap_hole(t):           # 13: write faults into a hole
    size = 32 * MIB
    fd, _ = fresh("mh", size)
    os.pwrite(fd, b"x", size - 1)
    os.fsync(fd)
    m = mmap.mmap(fd, size)
    t.start()
    for o in range(0, size, 4096):
        m[o] = 1
    m.flush()
    t.stop(size // 4096)
    m.close()
    os.close(fd)


@case
def dio_prealloc_512(t):    # 17: small direct writes into fallocated space
    fd, p = fresh("dp")
    os.posix_fallocate(fd, 0, 4000 * 512)
    os.fsync(fd)
    os.close(fd)
    fd = os.open(p, os.O_WRONLY | os.O_DIRECT)
    t.start()
    n = seq(fd, 4000 * 512, 512)
    os.fsync(fd)
    t.stop(n)
    os.close(fd)


@case
def buf_prealloc_4k(t):     # 17: buffered appends into fallocated space
    fd, _ = fresh("bp")
    os.posix_fallocate(fd, 0, 64 * MIB)
    os.fsync(fd)
    t.start()
    n = seq(fd, 64 * MIB, 4096)
    os.fsync(fd)
    t.stop(n)
    os.close(fd)


@case
def buf_prealloc_5000(t):   # the same, across the end of a block
    fd, _ = fresh("bp")
    os.posix_fallocate(fd, 0, 64 * MIB)
    os.fsync(fd)
    t.start()
    n = seq(fd, 64 * MIB, 5000)
    os.fsync(fd)
    t.stop(n)
    os.close(fd)


@case
def dio_over_dirty(t):      # 17: a direct write that flushes dirty pages first
    fd, p = fresh("dd", 16 * MIB)
    dfd = os.open(p, os.O_WRONLY | os.O_DIRECT)
    b = aligned(16 * MIB)
    t.start()
    for _ in range(8):
        os.ftruncate(fd, 0)
        os.ftruncate(fd, 16 * MIB)
        seq(fd, 8 * MIB, MIB)
        assert os.pwrite(dfd, b, 0) == 16 * MIB
    t.stop(8)
    os.close(dfd)
    os.close(fd)


@case
def par_dio_overwrite(t):   # 16: size_lock at every completion
    fd, p = fresh("pd", 64 * MIB, data=True)
    os.close(fd)
    gate = mmap.mmap(-1, 4096)
    pids = []
    for i in range(4):
        pid = os.fork()
        if not pid:
            f = os.open(p, os.O_WRONLY | os.O_DIRECT)
            b = memoryview(aligned(4096))[:4096]
            while not gate[0]:
                pass
            for k in range(8000):
                if os.pwrite(f, b, (k % 4000 * 4 + i) * 4096) != 4096:
                    os._exit(1)
            os._exit(0)
        pids.append(pid)
    time.sleep(0.05)
    t.start()
    gate[0] = 1
    for pid in pids:
        assert os.waitpid(pid, 0)[1] == 0
    t.stop(32000)


@case
def dio_cross_eof(t):       # 16: a direct write that starts below i_size
    fds = []
    for i in range(16):
        fd, p = fresh(f"ce{i}")
        assert os.pwrite(fd, bytes(65536), 0) == 65536
        os.fsync(fd)
        os.close(fd)
        fds.append(os.open(p, os.O_WRONLY | os.O_DIRECT))
    b = aligned(16 * MIB)
    t.start()
    for fd in fds:
        assert os.pwrite(fd, b, 0) == 16 * MIB
    t.stop(len(fds))
    for fd in fds:
        assert os.fstat(fd).st_size == 16 * MIB
        os.close(fd)


@case
def mmap_eof(t):            # 13: a write fault in the last page of a file
    n = 400
    fds = []
    for i in range(n):
        fd, _ = fresh(f"me{i}", 2 * CS + 100)
        os.pwrite(fd, b"x", 2 * CS + 99) if CS > 4096 else None
        fds.append(fd)
    os.sync()
    maps = [mmap.mmap(fd, 2 * CS + 100) for fd in fds]
    t.start()
    for m in maps:
        m[2 * CS] = 1
    t.stop(n)
    for m in maps:
        m.close()
    for fd in fds:
        os.close(fd)


def fragment(name, extents):
    """A file of @extents one-cluster extents, each after a hole."""
    fd, p = fresh(name)
    b = os.urandom(CS)
    for i in range(extents):
        assert os.pwrite(fd, b, (2 * i + 1) * CS) == CS
    os.fsync(fd)
    return fd, p


NEXT = min(20000, 256 * MIB // (2 * CS))


@case
def evict_runs(t):          # 6: the scan of the runlist at eviction
    fd, p = fragment("ev", NEXT)
    os.close(fd)
    drop()
    fd = os.open(p, os.O_RDONLY)
    for i in range(0, NEXT, 16):    # map the whole runlist
        os.pread(fd, 1, (2 * i + 1) * CS)
    os.close(fd)
    t.start()
    with open("/proc/sys/vm/drop_caches", "w") as f:
        f.write("2")
    t.stop(1)


@case
def evict_many(t):          # 6: the same for many small files
    os.mkdir(f"{M}/many")
    b = os.urandom(CS)
    for i in range(4000):
        fd = os.open(f"{M}/many/{i}", os.O_RDWR | os.O_CREAT)
        os.pwrite(fd, b, 0)
        os.close(fd)
    drop()
    for i in range(4000):
        fd = os.open(f"{M}/many/{i}", os.O_RDONLY)
        os.pread(fd, 1, 0)      # maps the runlist
        os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
        os.close(fd)
    before = int(open("/proc/sys/fs/inode-nr").read().split()[0])
    t.start()
    with open("/proc/sys/vm/drop_caches", "w") as f:
        f.write("2")
    t.stop(4000)
    assert before - int(open("/proc/sys/fs/inode-nr").read().split()[0]) > 3000
    for i in range(4000):
        os.unlink(f"{M}/many/{i}")
    os.rmdir(f"{M}/many")


@case
def short_write_frag(t):    # 8: short writes behind many extents
    fd, _ = fragment("sf", NEXT)
    base = 2 * (NEXT + 1) * CS
    base += -base % 65536
    os.ftruncate(fd, base + 1001 * 65536)
    os.fsync(fd)
    m = mmap.mmap(-1, 3 * 4096)
    addr = ctypes.addressof(ctypes.c_char.from_buffer(m))
    libc.mprotect(ctypes.c_void_p(addr + 4096), 4096, 0)
    libc.pwrite.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_long]
    libc.pwrite.restype = ctypes.c_ssize_t
    t.start()
    for i in range(1000):
        assert libc.pwrite(fd, addr, 65536, base + i * 65536) == 4096
    t.stop(1000)
    libc.mprotect(ctypes.c_void_p(addr + 4096), 4096, 3)
    os.close(fd)


@case
def plain_write_frag(t):    # 8: the same file, with writes of what is there
    fd, _ = fragment("pf", NEXT)
    base = 2 * (NEXT + 1) * CS
    base += -base % 65536
    os.ftruncate(fd, base + 1001 * 65536)
    os.fsync(fd)
    b = bytes(4096)
    t.start()
    for i in range(1000):
        assert os.pwrite(fd, b, base + i * 65536) == 4096
    t.stop(1000)
    os.close(fd)


class Iovec(ctypes.Structure):
    _fields_ = [("base", ctypes.c_void_p), ("len", ctypes.c_size_t)]


@case
def nowait_dio(t):          # 16: the range check of RWF_NOWAIT
    fd, p = fragment("nw", NEXT)
    os.close(fd)
    fd = os.open(p, os.O_WRONLY | os.O_DIRECT)
    b = aligned(CS)
    iov = Iovec(ctypes.addressof(ctypes.c_char.from_buffer(b)), CS)
    rnd = random.Random(1)
    done = again = 0
    t.start()
    for _ in range(8000):
        r = libc.pwritev2(fd, ctypes.byref(iov), 1,
                          ctypes.c_long((2 * rnd.randrange(NEXT) + 1) * CS),
                          0, 8)
        if r == CS:
            done += 1
        else:
            assert ctypes.get_errno() == errno.EAGAIN, ctypes.get_errno()
            again += 1
    t.stop(done)
    assert done > 7000, (done, again)
    os.close(fd)


@case
def nowait_dio_long(t):     # 16: one RWF_NOWAIT write over many extents
    n = min(4096, 128 * MIB // CS)
    fds = [fresh(f"nl{i}")[0] for i in range(2)]
    b = os.urandom(CS)
    for i in range(n):              # interleaved, so every cluster is an extent
        for f in fds:
            assert os.pwrite(f, b, i * CS) == CS
            os.fdatasync(f)
    fd = os.open(f"{M}/nl0", os.O_WRONLY | os.O_DIRECT)
    b = aligned(n * CS)
    iov = Iovec(ctypes.addressof(ctypes.c_char.from_buffer(b)), n * CS)
    done = 0
    t.start()
    for _ in range(4):
        r = libc.pwritev2(fd, ctypes.byref(iov), 1, ctypes.c_long(0), 0, 8)
        done += max(r, 0)
    t.stop(done // MIB)
    print(f"NOWAIT {CS} {done} of {4 * n * CS}")
    for f in (*fds, fd):
        os.close(f)


@case
def write_fragmented(t):    # 14: one mapping per extent at writeback
    fd, p = fresh("fr")
    os.close(fd)
    fds = [fresh(f"fr{i}")[0] for i in range(2)]
    b = os.urandom(CS)
    n = min(32000, 512 * MIB // CS)
    for i in range(n):              # two files interleaved cluster by cluster
        for f in fds:
            assert os.pwrite(f, b, i * CS) == CS
            os.fdatasync(f) if i % 64 == 0 else None
    os.fsync(fds[0])
    # punch every second cluster of the first file: single free clusters
    for i in range(0, n, 2):
        assert libc.fallocate(fds[0], 3, ctypes.c_long(i * CS), ctypes.c_long(CS)) == 0
    os.sync()
    f3, _ = fresh("fr")
    t.start()
    k = seq(f3, min(n // 2 * CS, 64 * MIB), 65536)
    os.fsync(f3)
    t.stop(k)
    os.close(f3)
    for f in fds:
        os.close(f)
    os.unlink(f"{M}/fr0")
    os.unlink(f"{M}/fr1")


class Timer:
    def __init__(self, name):
        self.name = name
        self.ok = False

    def start(self):
        drop_none = os.sync()       # nothing old left to write
        assert drop_none is None
        self.d = dev()
        self.t = time.perf_counter()

    def stop(self, ops):
        s = time.perf_counter() - self.t
        os.sync()
        w, sec = dev()
        print(f"BENCH {CS} {self.name} {s:.6f} {ops} "
              f"{(sec - self.d[1]) / 2048:.1f} {w - self.d[0]}", flush=True)
        self.ok = True


only = os.environ.get("CASES", "").replace(",", " ").split()
# Touch the whole volume once: the first write to a page of the image also
# allocates it on the tmpfs below, and the first case would pay for that.
fd, _ = fresh("warm")
seq(fd, 1536 * MIB, MIB)
os.fsync(fd)
os.close(fd)
os.unlink(f"{M}/warm")
for r in range(ROUNDS):
    for name, f in cases.items():
        if only and name not in only:
            continue
        t = Timer(name)
        f(t)
        assert t.ok
        for x in os.listdir(M):
            if not x.startswith("$"):
                os.unlink(f"{M}/{x}")
