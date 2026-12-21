# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): times the write paths that the
# ntfs delayed allocation fixes touch, one case per path (see
# bench_delalloc.py). It is a measurement, not a test: it is not in the
# default list and has no expected result beyond "every case did its work".
#
# Compare two kernels with several alternating boots of each, both built with
# "build_kernel.sh SRC OUT fast": the debug build measures KASAN and lockdep.
# GUEST_ENV: ROUNDS (rounds per boot, default 1), CASES (comma separated,
# default all). Needs MEM=5G: the volume is 2 GiB on tmpfs.
#
# Example:
#   MEM=5G SMP=4 CLUSTERS="4096 65536" tests/run_guest_script.sh BUILD WORK tests/bench_delalloc.sh
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=3g tmpfs /mnt
IMG=/mnt/bench.img
for cs in $CLUSTERS; do
	rm -f $IMG; truncate -s 2G $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "bench c$cs mkntfs"; continue; }
	loop=$(losetup -f --show $IMG) || { fail "bench c$cs losetup"; continue; }
	mount -i -t ntfs "$loop" "$M" || { fail "bench c$cs mount"; losetup -d "$loop"; continue; }
	if python3 "$HARNESS/bench_delalloc.py" "$M" "$loop" "$cs" "${ROUNDS:-1}"; then
		echo "PASS: bench c$cs"
	else
		fail "bench c$cs"
	fi
	umount "$M"; losetup -d "$loop"
done
echo "### done"
