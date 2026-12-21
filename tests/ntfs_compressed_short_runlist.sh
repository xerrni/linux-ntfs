# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): writes to a compressed file on a
# damaged volume, whose mapping pairs end inside the compression block although
# its allocated size covers all of it.
#
# The write replaces the runs of the whole block, so it must check that the
# runlist has them.  Without that the runlist can get a run of negative length.
# The writes may fail with EIO, but a block whose write worked must read back
# after a remount.  For each of $CLUSTERS up to 4096: write a 16-cluster block
# that does not compress, set the length of its run to 1 and its highest VCN to
# 0 in the MFT record, mount, write the block and the next one twice with data
# that compresses to 1 cluster (text), to about 5 (mixed) and not at all
# (noise), remount and compare; then a dmesg check.
#
# Example:
#   CLUSTERS=4096 tests/run_guest_script.sh BUILD WORK tests/ntfs_compressed_short_runlist.sh
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/short-rl.img
cat > /mnt/short_rl.py <<'PY'
import os, random, struct, sys
what, path, cs = sys.argv[1], sys.argv[2], int(sys.argv[3])
random.seed(1)
cb = 16 * cs
text = (b"compressible text " * (cb // 18 + 1))[:cb]
noise = random.randbytes(cb)
KINDS = {"text": text, "mixed": noise[:4 * cs] + text[4 * cs:], "noise": noise}
if what == "make":
    os.mkdir(f"{path}/c")
    for kind in KINDS:
        with open(f"{path}/c/short-{kind}", "wb") as f:
            os.setxattr(f.fileno(), "system.ntfs_attrib", struct.pack("<I", 0x800))
            f.write(random.randbytes(cb))
elif what == "damage":
    done = 0
    with open(path, "r+b") as f:
        img = f.read()
        for kind in KINDS:
            name = f"short-{kind}".encode("utf-16le")
            at = -1
            while (at := img.find(b"FILE", at + 1)) >= 0:
                rec = img[at:at + 1024]
                if at % 512 or name not in rec or not struct.unpack_from("<H", rec, 22)[0] & 1:
                    continue
                a = struct.unpack_from("<H", rec, 20)[0]
                while struct.unpack_from("<I", rec, a)[0] not in (0x80, 0xffffffff):
                    a += struct.unpack_from("<I", rec, a + 4)[0]
                if struct.unpack_from("<I", rec, a)[0] != 0x80 or not rec[a + 8]:
                    continue
                if not struct.unpack_from("<H", rec, a + 12)[0] & 1:
                    print(f"FAIL: short-{kind} is not compressed")
                    continue
                mp = a + struct.unpack_from("<H", rec, a + 32)[0]
                if struct.unpack_from("<Q", rec, a + 24)[0] != 15 or rec[mp] & 15 != 1 or rec[mp + 1] != 16:
                    print(f"FAIL: short-{kind}: mapping pairs {rec[mp:mp + 8].hex()} are not one run of 16")
                    continue
                f.seek(at + a + 24)
                f.write(bytes(8))
                f.seek(at + mp + 1)
                f.write(b"\1")
                done += 1
    print(f"damaged {done} files")
    if done < 3:
        print("FAIL: could not damage all files")
elif what == "check":
    for line in open("/mnt/short_rl.ok").read().split("\n")[:-1]:
        kind, ofs = line.split()
        try:
            with open(f"{path}/c/short-{kind}", "rb") as f:
                got = os.pread(f.fileno(), cb, int(ofs))
        except OSError as e:
            got = e.strerror
        if got == KINDS[kind]:
            print(f"{kind}: block at {ofs} reads back")
        else:
            print(f"FAIL: {kind}: the write at {ofs} worked, but after a remount the block differs"
                  + (f" ({got})" if isinstance(got, str) else ""))
else:
    ok = set()
    for kind, data in KINDS.items():
        try:
            fd = os.open(f"{path}/c/short-{kind}", os.O_RDWR)
        except OSError as e:
            print(f"{kind}: open: {e.strerror}")
            continue
        for ofs in 0, cb, 0, cb:
            try:
                os.pwrite(fd, data, ofs)
                os.fsync(fd)
                print(f"{kind}: write at {ofs} worked")
                ok.add((kind, ofs))
            except OSError as e:
                ok.discard((kind, ofs))
                print(f"{kind}: write at {ofs}: {e.strerror}")
        os.close(fd)
    with open("/mnt/short_rl.ok", "w") as f:
        f.writelines(f"{kind} {ofs}\n" for kind, ofs in sorted(ok))
PY
for cs in $CLUSTERS; do
	tag="compressed short runlist c$cs"
	mark "$tag"
	if [ "$cs" -gt 4096 ]; then
		echo "SKIP: $tag: no compression with clusters above 4096"
		continue
	fi
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	python3 /mnt/short_rl.py make "$M" "$cs" || fail "$tag setup"
	umount "$M"
	python3 /mnt/short_rl.py damage $IMG "$cs" > /mnt/short_rl.out 2>&1
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount again"; continue; }
	timeout 60 python3 /mnt/short_rl.py write "$M" "$cs" >> /mnt/short_rl.out 2>&1
	rc=$?
	umount "$M"
	if [ $rc = 0 ] && mount -i -t ntfs -o loop,ro $IMG "$M"; then
		python3 /mnt/short_rl.py check "$M" "$cs" >> /mnt/short_rl.out 2>&1
		umount "$M"
	fi
	cat /mnt/short_rl.out
	if [ $rc != 0 ] || grep -qE 'FAIL|Traceback' /mnt/short_rl.out; then
		fail "$tag (exit $rc)"
	else
		echo "PASS: $tag"
	fi
done
dmesg_check
echo "### done"
