# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a compressed file reads back what
# was written last.
#
# ntfs_read_compressed_block() read the clusters through the page cache of the
# block device, which the writes bypass, so after a write that reused clusters
# it returned what they had held before, or an error.
#
# For each of $COMP_CLUSTERS (default "512 4096") and for $SECS seconds
# (default 8): overwrite one compression block with a mix of data that does and
# does not compress, fsync, drop the file's page cache, but not that of the block
# device, and read it back. Then ntfsck -n and a dmesg check.
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/reread.img
cat > /mnt/reread.py <<'PY'
import os, random, sys, time
path, block, secs = sys.argv[1], 16 * int(sys.argv[2]), float(sys.argv[3])
random.seed(5)
kinds = {
    "random": random.randbytes,
    "letters": lambda n: bytes(97 + b % 26 for b in random.randbytes(n)),
    "abc": lambda n: bytes(97 + b % 3 for b in random.randbytes(n)),
    "text": lambda n: (b"a line of text %d\n" % random.randrange(9999) * (n // 10 + 1))[:n],
    "zeroes": bytes,
    "O": lambda n: b"O" * n,
}
names = list(kinds)
fd = os.open(path, os.O_RDWR | os.O_CREAT)
os.setxattr(path, "system.ntfs_attrib_be", b"\0\0\x08\0")    # compressed
os.pwrite(fd, b"O" * block, 0)
rounds, bad, end = 0, {}, time.time() + secs
while time.time() < end or rounds < 36:
    if rounds < 36:    # every pair of halves
        parts = [(names[rounds // 6], block // 2), (names[rounds % 6], block // 2)]
    else:
        parts, left = [], block
        while left:
            n = min(left, random.choice((1, 17, 100, 512, 1000, 4096, 5000, block // 2)))
            parts.append((random.choice(names), n))
            left -= n
    data = b"".join(kinds[k](n) for k, n in parts)
    os.pwrite(fd, data, 0)
    os.fsync(fd)
    os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
    try:
        why = "" if os.pread(fd, block, 0) == data else "other data"
    except OSError as e:
        why = e.strerror
    if why:
        bad[why] = bad.get(why, 0) + 1
        if sum(bad.values()) <= 3:
            print(f"round {rounds}: {why} after writing {parts[:4]}")
    rounds += 1
print(f"{rounds} rounds, wrong: {bad or 'none'}")
sys.exit(bool(bad))
PY
for cs in ${COMP_CLUSTERS:-512 4096}; do
	tag="compressed reread c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 256M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	if python3 /mnt/reread.py "$M/f" "$cs" "${SECS:-8}"; then
		echo "PASS: $tag"
	else
		fail "$tag"
	fi
	umount "$M"
	run_ntfsck $IMG "reread-c$cs"
done
rm -f $IMG
dmesg_check
echo "### done"
