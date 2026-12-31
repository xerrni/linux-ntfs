# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): btrfs truncates that fail, at
# the qgroup limit or with an injected allocation failure. The file must keep
# its size and data, or be truncated: no zeroes in place of data, no old data
# past EOF, and nothing for "btrfs check". Runs the scripts of tests/btrfs/,
# whose headers say what each one does, and turns their BAD lines into FAIL.
# Not in the default test list; run it by name. Needs CONFIG_FAULT_INJECTION
# (the "debug" flavour of build_kernel.sh) and btrfs-progs. About two minutes.
# BTRFS_ONLY="gup,left" runs only those scripts. truncate_left.sh is started once
# for each of its ways, so that the shards can take them apart.
# shardable
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=2g tmpfs /mnt
if ! command -v mkfs.btrfs > /dev/null || ! grep -qw btrfs /proc/filesystems; then
	fail "no mkfs.btrfs, or a kernel without btrfs"
	echo "### done"
	exit 0
fi
cases=()
for s in "$HARNESS"/btrfs/*.sh; do
	if [ "${s##*/}" = truncate_left.sh ]; then
		for how in extend fresh write append evict closed path otrunc falloc partial crash crash0 fsync rename encoded punch freeze send; do
			cases+=("$s $how")
		done
	else
		cases+=("$s")
	fi
done
for c in "${cases[@]}"; do
	read -r s how <<< "$c"
	t=${s##*/}; t=${t%.sh}
	if [ -n "${BTRFS_ONLY:-}" ] && [[ " ${BTRFS_ONLY//,/ } " != *" ${t#truncate_} "* ]]; then
		continue
	fi
	my_turn || continue
	name=$t${how:+ $how}
	mark "btrfs $name"
	HOW=$how SECS=${SECS:-8} bash "$s" "/mnt/$t" > "/mnt/$t.out" 2>&1
	cat "/mnt/$t.out"
	if grep -q '^BAD' "/mnt/$t.out" || ! grep -q '^\(RESULT\|same-size\)' "/mnt/$t.out"; then
		fail "btrfs $name"
	else
		echo "PASS: btrfs $name"
	fi
	rm -rf "/mnt/${t:?}"
done
dmesg_check
echo "### done"
