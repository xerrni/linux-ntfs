# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): the syzbot ci reproducer of
# "WARNING in iomap_iter" from ntfs_readahead(), reported on "ntfs: trim
# the sizes after a short write" v11
# (https://ci.syzbot.org/series/9c5fb049-3646-4d3b-8f57-43553c5c1bb0).
# syz_iomap_iter.c is syz-prog2c output (threaded, 3 procs, repeated): it
# mounts a crafted image, writes 0xfffffdef bytes from a short buffer with
# O_SYNC|O_APPEND and populates a private mapping of the same file at the
# same time.  Runs it for $SYZ_SECONDS (default 300) and fails on any
# kernel report.
. "$HARNESS/guest_lib.sh"
BIN=$HARNESS/syz_iomap_iter
[ -x "$BIN" ] || { fail "build $BIN on the host first"; exit 0; }
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
mark "syz iomap_iter"
d=$(mktemp -d /mnt/syz.XXXXXX)
(cd "$d" && timeout -s KILL "${SYZ_SECONDS:-300}" "$BIN" > "$W/syz.log" 2>&1)
echo "repro ran ${SYZ_SECONDS:-300} s, $(grep -c 'executing program' "$W/syz.log") programs"
echo "kernel ntfs messages, numbers folded:"
dmesg | grep -i ntfs | sed -E 's/^\[[ 0-9.]*\] //; s/[0-9]+/N/g' | sort | uniq -c | sort -rn | head -15
if dmesg | grep -q 'WARNING:.*iomap_iter\|iomap_iter_done'; then
	fail "syz iomap_iter WARNING"
	dmesg | grep -A12 'WARNING:.*iomap' | head -30
else
	echo "PASS: syz iomap_iter no WARNING"
fi
dmesg_check
echo "### done"
