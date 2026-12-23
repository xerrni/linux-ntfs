#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""
In-VM benchmark of defragmentation: three ways to do it on the same aged
volume, on a disk that is as slow as a hard disk.

Runs INSIDE the test VM as root (bench_online_defrag.sh starts it):

    python3 bench_online_defrag.py WORKDIR

WORKDIR/bench.json: {"ntfsdefrag": path, "ntfsck": path, "ways": [...]}. Way i
works on the disk /dev/vd<a+i>, each a copy of the same image:

  online   ntfsdefrag on the mounted volume
  offline  ntfsdefrag on the unmounted device
  rewrite  copy every fragmented file and rename the copy over it, which is what
           e4defrag and xfs_fsr come down to without a say in the place
  load     like online, with 4 KiB random reads and small synchronous writes of
           another program before it and while it runs

With "+c" at its end (offline+c), a way uses ntfsdefrag -c. At the end each volume
gets a new file as large as half of its free space, to see how it fares there.
Prints one JSON line per way.
"""
import hashlib
import json
import os
import random
import re
import statistics
import subprocess
import sys
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ntfs_ioctls as I  # noqa: E402

WORK = sys.argv[1]
CFG = json.load(open(os.path.join(WORK, "bench.json")))
MNT = "/mnt/bench"
SECTOR = 512
CLUSTER = 0         # of the volume, known when it is mounted


def run(*cmd, check=True):
    r = subprocess.run(cmd, capture_output=True, text=True, env={**os.environ, "LC_ALL": "C"})
    if check and r.returncode:
        raise RuntimeError(f"{cmd}: {r.returncode}\n{r.stdout[-2000:]}{r.stderr[-2000:]}")
    return r


def drop_caches():
    os.sync()
    with open("/proc/sys/vm/drop_caches", "w") as f:
        f.write("3")


def written(dev):
    """MiB read from and written to the disk so far."""
    with open(f"/sys/block/{os.path.basename(dev)}/stat") as f:
        s = f.read().split()
    return int(s[2]) * SECTOR / 2**20, int(s[6]) * SECTOR / 2**20


def extents(path):
    """Number of physically separate extents (FS_IOC_FIEMAP)."""
    fd = os.open(path, os.O_RDONLY)
    try:
        runs = I.file_runs(fd, CLUSTER)
    finally:
        os.close(fd)
    return sum(1 for i, (_v, lcn, _n) in enumerate(runs) if not i or lcn != runs[i - 1][1] + runs[i - 1][2])


def files():
    for root, _, names in os.walk(MNT):
        for name in names:
            path = os.path.join(root, name)
            if os.path.isfile(path) and not os.path.islink(path):
                yield path


def read_files(paths):
    """MiB, seconds to read the files from the disk, and the hash of their contents."""
    drop_caches()
    size, t0 = 0, time.monotonic()
    for p in paths:
        with open(p, "rb", buffering=0) as f:
            while n := len(f.read(1 << 20)):
                size += n
    t = time.monotonic() - t0
    h = hashlib.blake2b()
    for p in paths:
        with open(p, "rb") as f:
            while b := f.read(1 << 20):
                h.update(b)
    return size / 2**20, t, h.hexdigest()


class Load:
    """Another program on the volume: latencies of random reads and of appends with fsync."""

    def __init__(self, victim):
        self.victim, self.stop = victim, threading.Event()
        self.reads, self.syncs = [], []
        self.threads = [threading.Thread(target=self.reader), threading.Thread(target=self.writer)]

    def reader(self):
        rnd = random.Random(1)
        fd = os.open(self.victim, os.O_RDONLY)
        size = os.fstat(fd).st_size
        while not self.stop.is_set():
            off = rnd.randrange(size // 4096) * 4096
            os.posix_fadvise(fd, off, 4096, os.POSIX_FADV_DONTNEED)
            os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_RANDOM)
            t0 = time.monotonic()
            os.pread(fd, 4096, off)
            self.reads.append(time.monotonic() - t0)
            self.stop.wait(0.05)
        os.close(fd)

    def writer(self):
        path = os.path.join(MNT, "bench-log")
        with open(path, "ab", buffering=0) as f:
            while not self.stop.is_set():
                t0 = time.monotonic()
                f.write(b"x" * 200)
                os.fsync(f.fileno())
                self.syncs.append(time.monotonic() - t0)
                self.stop.wait(0.2)

    def __enter__(self):
        for t in self.threads:
            t.start()
        return self

    def __exit__(self, *_):
        self.stop.set()
        for t in self.threads:
            t.join()

    def result(self):
        out = {}
        for name, v in (("read", self.reads), ("fsync", self.syncs)):
            v = sorted(v)
            out[name] = {"n": len(v), "p50_ms": round(statistics.median(v) * 1e3, 1),
                         "p99_ms": round(v[int(len(v) * 0.99)] * 1e3, 1), "max_ms": round(v[-1] * 1e3, 1)}
        return out


def rewrite(paths):
    for p in paths:
        with open(p, "rb") as src, open(p + ".defrag", "wb") as dst:
            size = os.fstat(src.fileno()).st_size
            os.posix_fallocate(dst.fileno(), 0, size) if size else None
            while b := src.read(4 << 20):
                dst.write(b)
            dst.flush()
            os.fsync(dst.fileno())
        os.rename(p + ".defrag", p)
    os.sync()


def number(pattern, text):
    m = re.search(pattern, text)
    return m.group(1) if m else None


def report(dev):
    t = run(CFG["ntfsdefrag"], "-a", "-T0", dev).stdout
    return {"fragmented": int(number(r"fragmented: (\d+) of", t)), "excess": int(number(r"(\d+) excess", t)),
            "free_extents": int(number(r"in (\d+) extents", t)), "largest_free": number(r"largest ([\d.]+ \S+?);", t)}


def new_file(r):
    """Write a file into the free space, and see in how many pieces it is."""
    st = os.statvfs(MNT)
    path, size = os.path.join(MNT, "new-file"), st.f_bavail * st.f_bsize // 2 >> 20
    drop_caches()
    t0 = time.monotonic()
    with open(path, "wb") as f:
        for i in range(size):
            f.write(i.to_bytes(4, "little") * (1 << 18))
        os.fsync(f.fileno())
    r["new_mib"], r["new_write_mib_s"] = size, round(size / (time.monotonic() - t0), 1)
    r["new_extents"] = extents(path)
    _, t, _ = read_files([path])
    r["new_read_mib_s"] = round(size / t, 1)


def one(name, dev):
    global CLUSTER
    way, _, compact = name.partition("+")
    tool = [CFG["ntfsdefrag"], "-T0"] + (["-c"] if compact else [])
    r = {"way": name, "before": report(dev)}
    run("mount", "-i", "-t", "ntfs", dev, MNT)
    CLUSTER = os.statvfs(MNT).f_bsize
    bad = sorted(p for p in files() if extents(p) > 1)
    r["fragmented_files"] = len(bad)
    size, t, digest = read_files(bad)
    r["data_mib"], r["read_before_mib_s"] = round(size), round(size / t, 1)
    if way == "load":
        good = max((p for p in files() if p not in bad), key=os.path.getsize)
        with Load(good) as idle:
            time.sleep(10)
        r["load_idle"] = idle.result()
    if way in ("offline", "rewrite"):
        plan = None
    else:
        plan = MNT
    if way == "offline":
        run("umount", MNT)
        plan = dev
    if plan:
        t = run(*tool, "--plan", plan).stdout
        r["plan_time"] = number(r"time: about (.*?) \(", t)
        r["plan_move"] = number(r"data to move: ([\d.]+ \S+);", t)
        r["plan_least"] = number(r"about ([\d.]+ \S+) cannot", t)
    drop_caches()
    d0, c0, t0 = written(dev), os.times(), time.monotonic()
    if way == "rewrite":
        rewrite(bad)
    elif way == "load":
        with Load(good) as busy:
            out = run(*tool, MNT).stdout
        r["load_busy"] = busy.result()
        r["moves_failed"] = number(r"(\d+) moves failed", out)
    else:
        run(*tool, plan)
    os.sync()
    c1, d1 = os.times(), written(dev)
    r["seconds"] = round(time.monotonic() - t0, 1)
    r["cpu_s"] = round(c1.children_user + c1.children_system - c0.children_user - c0.children_system
                       + c1.user + c1.system - c0.user - c0.system, 2)
    r["disk_read_mib"], r["disk_written_mib"] = round(d1[0] - d0[0]), round(d1[1] - d0[1])
    if way == "offline":
        run("mount", "-i", "-t", "ntfs", dev, MNT)
    size, t, after = read_files(bad)
    r["read_after_mib_s"], r["contents_ok"] = round(size / t, 1), after == digest
    run("umount", MNT)
    r["after"] = report(dev)
    r["ntfsck"] = run(CFG["ntfsck"], "-n", dev, check=False).returncode
    run("mount", "-i", "-t", "ntfs", dev, MNT)
    new_file(r)
    run("umount", MNT)
    return r


def main():
    os.makedirs("/mnt", exist_ok=True)
    run("mount", "-t", "tmpfs", "tmpfs", "/mnt")
    os.makedirs(MNT)
    out = open(os.path.join(WORK, "bench-results.jsonl"), "a")
    for i, way in enumerate(CFG["ways"]):
        r = one(way, f"/dev/vd{chr(ord('a') + i)}")
        r.update(CFG.get("tag", {}))
        print(json.dumps(r), flush=True)
        out.write(json.dumps(r) + "\n")
        out.flush()


main()
