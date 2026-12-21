# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): fstests on btrfs with 16K and
# 64K nodes, for the btrfs truncate, setattr and qgroup patches. Not in the
# default test list; run it by name (test-kernel.yml: tests=fstests_btrfs).
# Tests: the qgroup tests, the tests of setuid and setgid clearing, btrfs/232
# three times (it failed in 11 of 360 runs), and those of fstests/patches:
# btrfs/366, btrfs/368, btrfs/369 and generic/819. generic/819 fails until the
# "nbytes" fix is merged.
# FSTESTS_TESTS and FSTESTS_SECTIONS replace the lists, see fstests_iomap.sh,
# which does the work and prints the PASS, FAIL and NOTRUN lines.
# shardable
FSTESTS_TESTS=${FSTESTS_TESTS:-btrfs/017 btrfs/042 btrfs/091 btrfs/099 btrfs/119 btrfs/121 btrfs/122 btrfs/123 btrfs/126 btrfs/152 btrfs/153 btrfs/166 btrfs/171 btrfs/180 btrfs/190 btrfs/193 btrfs/210 btrfs/224 btrfs/230 btrfs/232 btrfs/232 btrfs/232 btrfs/262 btrfs/301 btrfs/316 btrfs/328 btrfs/331 btrfs/332 btrfs/340 btrfs/358 btrfs/366 btrfs/368 btrfs/369 generic/819 generic/128 generic/129 generic/193 generic/355 generic/513 generic/673 generic/674 generic/675 generic/683 generic/684 generic/685 generic/686 generic/687 generic/688}
FSTESTS_SECTIONS=${FSTESTS_SECTIONS:-btrfs_4k,btrfs_n64k}
. "$HARNESS/fstests_iomap.sh"
