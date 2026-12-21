# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): fstests on XFS and ext4,
# for the iomap buffered write path that delalloc punch takes after a short
# or failed write, and on btrfs (no iomap for buffered writes) to check the
# tests of fstests/patches on one more file system. Not in the default test list; run it by name
# (test-kernel.yml: tests=fstests_iomap, about an hour per two sections on
# the fast kernel). Sections: xfs_1k and xfs_4k (mkfs.xfs -b size=1024 and
# 4096), ext4_1k and ext4_4k (mkfs.ext4 -b 1024 and 4096, mounted with
# buffered_iomap: without it ext4 does not use iomap for buffered writes),
# btrfs_4k (mkfs.btrfs -s 4096, mounted with nodiscard).
# Tests: the quick tests of generic/ and of the file system's own directory
# in the groups rw, punch, prealloc, enospc, mmap, quota, zero, collapse and
# insert, without those also in a group that does not reach buffered writes
# (clone, dedupe, aio, fiemap, swap, encrypt, verity, casefold, idmapped,
# attr, acl) or that is slow or destructive (dangerous, stress, soak,
# long_rw, recoveryloop), plus the fsx tests generic/075, 091, 112, 127, 263
# and 469 and generic/816 to 818. Prints PASS, FAIL and NOTRUN lines per test
# and section (NOTRUN is not counted) and one summary line per section.
# Environment: FSTESTS (an xfstests tree built with fstests/patches),
# FSTESTS_SECTIONS (comma separated, default all five), FSTESTS_TESTS
# (replaces the computed list), FSTESTS_SECTION_TIMEOUT (seconds one check
# run may take, default 3000), FSTESTS_TEST_TIMEOUT (seconds one test may
# take before it is killed, default 900), FSTESTS_TEST_SIZE and
# FSTESTS_SCRATCH_SIZE (loop devices on a tmpfs, default 2G and 3G; give the
# VM MEM=8G).
# Results: $W/fstests-results/<section>/.
# SHARD=I/N (tests/run_reproducers.sh sets it) runs only part I of N of the
# section and test pairs; the dmesg check runs in every part.
# shardable
. "$HARNESS/guest_lib.sh"
# CI branch btrfs-truncate-v6-ci only: the qgroup and setuid tests and the
# four new tests, with 16K and 64K nodes
FSTESTS_TESTS=${FSTESTS_TESTS:-btrfs/017 btrfs/042 btrfs/091 btrfs/099 btrfs/119 btrfs/121 btrfs/122 btrfs/123 btrfs/126 btrfs/152 btrfs/153 btrfs/166 btrfs/171 btrfs/180 btrfs/190 btrfs/193 btrfs/210 btrfs/224 btrfs/230 btrfs/232 btrfs/232 btrfs/232 btrfs/262 btrfs/301 btrfs/316 btrfs/328 btrfs/331 btrfs/332 btrfs/340 btrfs/358 btrfs/366 btrfs/368 btrfs/369 generic/819 generic/128 generic/129 generic/193 generic/355 generic/513 generic/673 generic/674 generic/675 generic/683 generic/684 generic/685 generic/686 generic/687 generic/688}
SECTIONS=$(echo "${FSTESTS_SECTIONS:-btrfs_4k,btrfs_n64k}" | tr , ' ')
STIMEOUT=${FSTESTS_SECTION_TIMEOUT:-3000}
TTIMEOUT=${FSTESTS_TEST_TIMEOUT:-900}
if ! [ -x "${FSTESTS:-}/check" ]; then
	fail "no fstests tree at '${FSTESTS:-}' (build xfstests with fstests/patches and set FSTESTS)"
	echo "### done"
	exit 0
fi
tests_for() {	# tests_for FSTYP: the computed test list, sorted
	(cd "$FSTESTS/tests" && grep -H '^_begin_fstest' generic/[0-9]* $1/[0-9]* 2>/dev/null) |
	awk '{
		q = 0; io = 0; bad = 0
		for (i = 2; i <= NF; i++) {
			if ($i == "quick") q = 1
			if ($i ~ /^(rw|punch|prealloc|enospc|mmap|quota|zero|collapse|insert)$/) io = 1
			if ($i ~ /^(clone.*|dedupe|aio|fiemap|swap|encrypt|verity|casefold|idmapped|attr|acl)$/) bad = 1
			if ($i ~ /^(dangerous.*|stress|soak|long_rw|recoveryloop)$/) bad = 1
		}
		sub(/:.*/, "", $1)
		if (q && io && !bad) print $1
	}'
	printf 'generic/%s\n' 075 091 112 127 263 469 816 817 818
}
# PAIRS: "section:test" this run takes, every Nth from I
PAIRS=
i=0
for sec in $SECTIONS; do
	case $sec in
	xfs_*) fs=xfs ;;
	ext4_*) fs=ext4 ;;
	btrfs_*) fs=btrfs ;;
	*) fail "unknown section $sec"; continue ;;
	esac
	for t in ${FSTESTS_TESTS:-$(tests_for $fs | sort -u)}; do
		i=$((i + 1))
		[ -z "${SHARD:-}" ] ||
			[ $(((i - 1) % ${SHARD#*/})) = $((${SHARD%/*} - 1)) ] || continue
		PAIRS="$PAIRS $sec:$t"
	done
done
echo "shard ${SHARD:-1/1}: $(echo $PAIRS | wc -w) of $i section and test pairs"
if [ -z "$PAIRS" ]; then
	dmesg_check
	echo "### done"
	exit 0
fi
# no udev in the guest: dmsetup (dm-flakey tests) would wait for it forever
export DM_DISABLE_UDEV=1
# and hide the host's /run/udev, or libdevmapper takes udev for running and
# prints a notice about DM_DISABLE_UDEV into the output of every dm test
[ -d /run/udev ] && mount -t tmpfs tmpfs /run/udev
echo "memory: $(awk '/MemTotal/{print $2 " kB"}' /proc/meminfo), cpus: $(nproc)"
mountpoint -q /mnt || mount -t tmpfs -o size=90% tmpfs /mnt
# check and the tests keep their temporary files in /tmp, which is the
# host's, read-only (TMPDIR does not reach the guest scripts)
mountpoint -q /tmp || mount -t tmpfs -o size=512m tmpfs /tmp
# bash process substitution (<(...)), which fstests uses, needs /dev/fd,
# and the guest's devtmpfs does not have it
for i in fd:/proc/self/fd stdin:/proc/self/fd/0 stdout:/proc/self/fd/1 stderr:/proc/self/fd/2; do
	[ -e /dev/${i%%:*} ] || ln -s ${i#*:} /dev/${i%%:*}
done
mkdir -p /mnt/xfstests
tar -C "$FSTESTS" --exclude=.git -cf - . | tar -C /mnt/xfstests -xf -
mkdir -p /mnt/fstests/test /mnt/fstests/scratch
# Commands fstests finds first in PATH, for this guest:
# - udevadm does nothing: there is no udev, and "udevadm wait", which fstests
#   runs after dmsetup create, timed out after 60 s, so the dm-flakey tests
#   failed or were skipped with their device left over, which kept the
#   scratch device busy for the next tests;
# - realpath fails quietly on an empty argument, as GNU realpath -q does:
#   fstests runs realpath -q "$SCRATCH_LOGDEV" on every ext4 mount even
#   without a log device, and uutils realpath (Ubuntu 26.04) prints a clap
#   error into the test's output.
mkdir -p /mnt/bin
printf '#!/bin/sh\nexit 0\n' > /mnt/bin/udevadm
printf '#!/bin/sh\nfor a; do [ -n "$a" ] || exit 1; done\nexec %s "$@"\n' \
	"$(command -v realpath)" > /mnt/bin/realpath
# - su switches the user with setpriv, without PAM: the Ubuntu runner's su
#   fails for fsgqa in the guest, and fstests then skipped every test that
#   needs that user ("fsgqa cannot execute commands").
cat > /mnt/bin/su <<'SU'
#!/bin/sh
shell= cmd= has_cmd= user=root
while [ $# -gt 0 ]; do
	case $1 in
	-s) shell=$2; shift 2 ;;
	-s*) shell=${1#-s}; shift ;;
	-c) cmd=$2; has_cmd=1; shift 2 ;;
	-|-l) shift ;;
	-*) echo "su: option $1 not supported here" >&2; exit 1 ;;
	*) user=$1; shift ;;
	esac
done
[ -n "$shell" ] || shell=$(getent passwd "$user" | cut -d: -f7)
gid=$(id -g "$user") || exit 1
export USER="$user" LOGNAME="$user"
set -- setpriv --reuid "$user" --regid "$gid" --init-groups "${shell:-/bin/sh}"
[ -z "$has_cmd" ] || set -- "$@" -c "$cmd"
exec "$@"
SU
chmod +x /mnt/bin/udevadm /mnt/bin/realpath /mnt/bin/su
[ "$(echo 'id -un' | /mnt/bin/su fsgqa)" = fsgqa ] || fail "cannot run commands as fsgqa"
# - the GNU chown, chgrp and touch where they are installed with a prefix: the
#   messages of the uutils ones (Ubuntu 26.04) differ from generic/193.out
for p in chown chgrp touch; do
	if g=$(command -v gnu$p); then ln -sf "$g" /mnt/bin/$p; else echo "no gnu$p"; fi
done
export PATH=/mnt/bin:$PATH
for p in mkfs.xfs xfs_io xfs_repair mkfs.ext4 e2fsck mkfs.btrfs btrfs; do
	command -v $p > /dev/null || fail "no $p"
done
mkfs.xfs -V; mkfs.ext4 -V 2>&1 | head -1; mkfs.btrfs --version
watchdog() {	# kill a test that runs longer than TTIMEOUT seconds
	local pid t c
	while sleep 30; do
		ps -eo pid=,etimes=,args= |
		awk -v lim="$TTIMEOUT" '$3 ~ /bash$/ && $4 ~ /^\.\/tests\/[a-z0-9]+\/[0-9]+$/ && $2 > lim { print $1, $4 }' |
		while read -r pid t; do
			echo "watchdog: $t ran over $TTIMEOUT s, killing it"
			for c in $(ps -eo pid=,ppid= | awk -v p="$pid" '$2 == p { print $1 }'); do
				pkill -KILL -P "$c"; kill -KILL "$c"
			done
			kill -KILL "$pid"
		done
	done
}
watchdog &
wpid=$!
for sec in $SECTIONS; do
	list=$(for p in $PAIRS; do [ "${p%%:*}" = "$sec" ] && echo "${p#*:}"; done | tr '\n' ' ')
	[ -n "$list" ] || continue
	# new loop devices for every section: a test can leave the old ones
	# busy (xfs/550 did), and then check cannot make the next section's file
	# systems on them
	rm -f /mnt/test-$sec.img /mnt/scratch-$sec.img
	truncate -s "${FSTESTS_TEST_SIZE:-2G}" /mnt/test-$sec.img
	truncate -s "${FSTESTS_SCRATCH_SIZE:-3G}" /mnt/scratch-$sec.img
	tdev=$(losetup -f --show /mnt/test-$sec.img)
	sdev=$(losetup -f --show /mnt/scratch-$sec.img)
	case $sec in
	xfs_1k) fs=xfs; mkfs="-b size=1024"; mnt="" ;;
	xfs_4k) fs=xfs; mkfs="-b size=4096"; mnt="" ;;
	ext4_1k) fs=ext4; mkfs="-b 1024"; mnt="-o buffered_iomap" ;;
	ext4_4k) fs=ext4; mkfs="-b 4096"; mnt="-o buffered_iomap" ;;
	# btrfs turns on discard=async on the non-rotational loop devices,
	# and generic/818 does not run with discard
	btrfs_4k) fs=btrfs; mkfs="-s 4096"; mnt="-o nodiscard" ;;
	btrfs_n64k) fs=btrfs; mkfs="-s 4096 -n 65536"; mnt="-o nodiscard" ;;
	esac
	cat > /mnt/xfstests/local.config <<EOF
[$sec]
FSTYP=$fs
TEST_DEV=$tdev
TEST_DIR=/mnt/fstests/test
SCRATCH_DEV=$sdev
SCRATCH_MNT=/mnt/fstests/scratch
MKFS_OPTIONS="$mkfs"
MOUNT_OPTIONS="$mnt"
TEST_FS_MOUNT_OPTS="$mnt"
RECREATE_TEST_DEV=true
RESULT_BASE=$W/fstests-results
EOF
	cat /mnt/xfstests/local.config
	# check mounts the test device before it recreates it
	case $fs in
	xfs) mkfs.xfs -f -q $mkfs "$tdev" ;;
	ext4) mkfs.ext4 -F -q $mkfs "$tdev" ;;
	btrfs)
		# shellcheck disable=SC2086 # $mkfs holds several options
		mkfs.btrfs -f -q $mkfs "$tdev" ;;
	esac || fail "mkfs $sec"
	if [ -n "$mnt" ]; then	# is the mount option in effect, and what does mount say
		mount -t $fs $mnt "$tdev" /mnt/fstests/test
		echo "mount $mnt: exit status $?"
		grep " /mnt/fstests/test " /proc/mounts
		umount /mnt/fstests/test
	fi
	echo "tests of $sec ($(echo $list | wc -w)): $list"
	mark "fstests $sec"
	t0=$SECONDS
	(cd /mnt/xfstests && timeout -k 60 "$STIMEOUT" ./check -s $sec -R xunit $list) > $W/check-$sec.out 2>&1
	rc=$?
	echo "check $sec: exit status $rc after $((SECONDS - t0)) s"
	[ $rc = 124 ] && fail "fstests $sec: stopped after $STIMEOUT s"
	umount /mnt/fstests/scratch /mnt/fstests/test 2>/dev/null
	dmsetup remove_all 2>/dev/null
	losetup -d "$tdev" "$sdev" || echo "loop devices of $sec stay busy"
	rm -f /mnt/test-$sec.img /mnt/scratch-$sec.img
	tail -n 8 $W/check-$sec.out
	python3 - "$W/fstests-results/$sec/result.xml" "$sec" $list <<'EOF'
import sys
import xml.etree.ElementTree as ET
path, section, tests = sys.argv[1], sys.argv[2], sys.argv[3:]
try:
    cases = {c.get("name"): c for c in ET.parse(path).getroot().iter("testcase")}
except (OSError, ET.ParseError) as e:
    cases = {}
    print(f"FAIL: fstests {section}: no report ({e})")
n = {"pass": 0, "fail": 0, "notrun": 0}
for t in tests:
    c = cases.get(t)
    if c is None:
        print(f"FAIL: {t} {section}: did not run")
        n["fail"] += 1
    elif c.find("skipped") is not None:
        print(f"NOTRUN: {t} {section}: {c.find('skipped').get('message', '')}")
        n["notrun"] += 1
    elif c.find("failure") is not None or c.find("error") is not None:
        e = c.find("failure") if c.find("failure") is not None else c.find("error")
        print(f"FAIL: {t} {section}: {e.get('message', '')}")
        n["fail"] += 1
    else:
        print(f"PASS: {t} {section} {c.get('time', '')}s")
        n["pass"] += 1
print(f"### section {section}: {n['pass']} pass, {n['fail']} fail, {n['notrun']} not run")
EOF
	for f in "$W"/fstests-results/$sec/*/*.out.bad; do
		[ -f "$f" ] || continue
		t=${f#$W/fstests-results/$sec/}; t=${t%.out.bad}
		echo "--- $sec $t: diff of the expected output"
		diff -u /mnt/xfstests/tests/$t.out "$f" | head -n 20
	done
done
kill $wpid
dmesg | grep -m3 -E "SGI XFS with|EXT4-fs.*buffered_iomap|Btrfs loaded"
dmesg_check
echo "### done"
