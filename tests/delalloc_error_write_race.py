#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Writers for delalloc_error_write_race.sh, and the check of their records.

  write MNT LOG SECS   two writers and one process whose fsync() calls fail
  check MNT LOG        read the acknowledged records back

A record is one 512 byte block with the number of its writer and a count that
only goes up. Every writer has blocks of its own, but all share the folios.
The log has the last acknowledged count of each block.

Example: delalloc_error_write_race.py write /mnt/ntfs /tmp/acked 8
"""
import json
import os
import random
import struct
import sys
import time

BLOCK, WRITERS, FILES = 512, 3, 40
BLOCKS = 16384      # per file: 8 MiB


def record(who, count):
    return (struct.pack("<4sIQ", b"RECD", who, count) * (BLOCK // 16))


def writer(mnt, who, stop, out):
    """Write and fsync; who 2 has its fsync() calls fail and logs nothing."""
    rnd, acked, count = random.Random(who), {}, 0
    good = bad = 0
    nth = os.open("/proc/thread-self/fail-nth", os.O_RDWR) if who == 2 else -1
    number = fd = -1
    while time.time() < stop:
        # another file every 0.2 s, the same one for all writers
        slot = int((stop - time.time()) * 5) % FILES
        if slot != number:
            if fd >= 0:
                os.close(fd)
            number = slot
            fd = os.open(f"{mnt}/f{number}", os.O_CREAT | os.O_RDWR, 0o644)
            try:
                os.fsync(fd)    # takes an error from before the open
            except OSError:
                pass
        new = {}
        base = int(time.time() * 50) * 7919 % (BLOCKS // 64) * 64
        burst = rnd.choice((1, 2, 8, 200))
        for _ in range(burst):
            # a long burst stays in one page, so that it meets the writeback of
            # that page while its fsync() is far away
            span = 6 if burst == 200 else 63
            block = base + rnd.randrange(span // WRITERS) * WRITERS + who
            count += 1
            try:
                os.pwrite(fd, record(who, count), block * BLOCK)
                new[f"{number}.{block}"] = count
            except OSError:
                pass
        if who == 2:
            # the first allocations of an fsync() are those of the cluster
            os.pwrite(nth, str(rnd.randrange(1, 4)).encode(), 0)
        try:
            os.fsync(fd)
            acked.update(new)
            good += 1
        except OSError:
            bad += 1
        if who == 2:
            os.pwrite(nth, b"0", 0)
    print(f"writer {who}: {good} fsync calls succeeded, {bad} failed", flush=True)
    with open(f"{out}.{who}", "w", encoding="ascii") as log:
        json.dump(acked, log)
    return bad


def write(mnt, out, secs):
    for number in range(FILES):
        fd = os.open(f"{mnt}/f{number}", os.O_CREAT | os.O_RDWR, 0o644)
        os.ftruncate(fd, BLOCKS * BLOCK)
        os.close(fd)
    os.sync()
    stop, pids = time.time() + secs, []
    for who in range(WRITERS):
        pid = os.fork()
        if not pid:
            failed = 1
            try:
                bad = writer(mnt, who, stop, out)
                failed = who == 2 and not bad
                if failed:
                    print("no fsync() call failed, nothing was tested", flush=True)
            finally:
                os._exit(1 if failed else 0)
        pids.append(pid)
    return any([os.waitpid(pid, 0)[1] for pid in pids])


def check(mnt, out):
    lost = torn = total = 0
    for who in range(WRITERS):
        with open(f"{out}.{who}", encoding="ascii") as log:
            acked = json.load(log)
        for key, count in acked.items():
            number, block = map(int, key.split("."))
            with open(f"{mnt}/f{number}", "rb") as f:
                f.seek(block * BLOCK)
                data = f.read(BLOCK)
            # A later write whose fsync() failed may have reached the disk in part
            # (the copy can change a page under writeback), so the pieces of a
            # block can differ, but none may be older than what was acknowledged.
            pieces = [struct.unpack("<4sIQ", data[at:at + 16]) for at in range(0, BLOCK, 16)]
            total += 1
            counts = sorted({seen for _, _, seen in pieces})
            if any(piece[:2] != (b"RECD", who) or piece[2] < count for piece in pieces):
                lost += 1
                if lost <= 5:
                    print(f"file {number} block {block}: writer {who} count {count}, "
                          f"found counts {counts[:4]}, starts with {data[:16].hex()}")
            elif len(counts) > 1:
                torn += 1
                if torn <= 5:
                    print(f"file {number} block {block}: writer {who} count {count}, "
                          f"torn by a later write, counts {counts[:4]}")
    print(f"{torn} blocks torn by a later write that was not acknowledged")
    print(f"{lost} of {total} acknowledged records lost")
    return lost or not total


if __name__ == "__main__":
    if len(sys.argv) == 5 and sys.argv[1] == "write":
        sys.exit(bool(write(sys.argv[2], sys.argv[3], float(sys.argv[4]))))
    if len(sys.argv) == 4 and sys.argv[1] == "check":
        sys.exit(bool(check(sys.argv[2], sys.argv[3])))
    sys.exit(__doc__)
