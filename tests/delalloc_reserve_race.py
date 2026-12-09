#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Delayed allocation must not reserve more clusters than are free.

    delalloc_reserve_race.py DIR CLUSTER SECONDS [WRITERS]

A buffered write into a hole reserves the clusters it will need at
writeback. If two writers to different files can both see the same free
clusters before either one counts them as reserved, the writes succeed but
writeback later runs out of space and loses the data.

Allocations that do not go through delayed allocation must not take
clusters that a buffered write has reserved either.

Each round keeps a few dozen clusters free (a filler file takes the rest),
then starts WRITERS processes at once. Each one fills its own sparse file
one cluster at a time from the start until ENOSPC. The even ones use
buffered writes, the odd ones fallocate(), which allocates right away.
The round fails if the writers together got more clusters than were free
before they started, or if fsync() of a file then fails. Prints PASS or
FAIL with the round.
"""
import errno
import os
import sys
import time

top, cs, seconds = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
writers = int(sys.argv[4]) if len(sys.argv) > 4 else 8
span = 256 * cs  # sparse size of each writer's file
target = 4 * writers  # free clusters at the start of a round


def free_clusters():
    st = os.statvfs(top)
    return st.f_bavail * st.f_frsize // cs


def sync_all(fds):
    for fd in fds:
        os.fsync(fd)
    os.sync()


def fill(fd, nclu):
    """Grow the filler by up to nclu clusters, stop at ENOSPC."""
    end = os.fstat(fd).st_size
    buf = b"\xaa" * cs
    for i in range(nclu):
        try:
            os.pwrite(fd, buf, end + i * cs)
        except OSError as e:
            if e.errno != errno.ENOSPC:
                raise
            os.ftruncate(fd, end + i * cs)
            break
    os.fsync(fd)


def writer(path, falloc, go_r, res_w):
    fd = os.open(path, os.O_WRONLY)
    os.read(go_r, 1)
    buf = b"\x55" * cs
    n = 0
    while n * cs < span:
        try:
            if falloc:
                os.posix_fallocate(fd, n * cs, cs)
            else:
                os.pwrite(fd, buf, n * cs)
        except OSError as e:
            if e.errno != errno.ENOSPC:
                os.write(res_w, f"err {e.errno}\n".encode())
                os._exit(1)
            break
        n += 1
    os.write(res_w, f"{n}\n".encode())
    os.close(fd)
    os._exit(0)


paths = [os.path.join(top, f"w{i}") for i in range(writers)]
fds = []
for p in paths:
    fd = os.open(p, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
    fds.append(fd)
filler = os.open(os.path.join(top, "filler"), os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o644)
fill(filler, 1 << 40)

rounds = 0
deadline = time.monotonic() + seconds
while time.monotonic() < deadline:
    rounds += 1
    for fd in fds:
        os.ftruncate(fd, 0)
        os.ftruncate(fd, span)
    sync_all(fds)
    free = free_clusters()
    if free > 2 * target:
        fill(filler, free - target)
    elif free < target // 2:
        size = os.fstat(filler).st_size
        os.ftruncate(filler, max(0, size - (target - free) * cs))
        os.fsync(filler)
    sync_all(fds)
    free = free_clusters()

    go_r, go_w = os.pipe()
    res_r, res_w = os.pipe()
    pids = []
    for i, p in enumerate(paths):
        pid = os.fork()
        if pid == 0:
            os.close(go_w)
            os.close(res_r)
            writer(p, i % 2, go_r, res_w)
        pids.append(pid)
    os.close(go_r)
    os.close(res_w)
    os.write(go_w, b"x" * writers)
    os.close(go_w)
    out = b""
    while True:
        chunk = os.read(res_r, 4096)
        if not chunk:
            break
        out += chunk
    os.close(res_r)
    for pid in pids:
        os.waitpid(pid, 0)
    lines = out.decode().split()
    if "err" in lines:
        print(f"FAIL: round {rounds}: a writer failed: {out.decode().strip()}")
        sys.exit(1)
    written = sum(int(x) for x in lines)

    bad = []
    for p, fd in zip(paths, fds):
        try:
            os.fsync(fd)
        except OSError as e:
            bad.append(f"{os.path.basename(p)}: {os.strerror(e.errno)}")
    if written > free or bad:
        print(f"FAIL: round {rounds}: {free} clusters free, writers got "
              f"{written}; fsync errors: {', '.join(bad) or 'none'}")
        sys.exit(1)

print(f"PASS: {rounds} rounds, {writers} writers, ~{target} free clusters each")
