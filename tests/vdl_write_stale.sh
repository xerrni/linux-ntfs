# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a file whose initialized size
# is 0 below an allocated size of 64 clusters (at least 2 MiB), filled with
# 0xab before set_init_size.py lowered it, as Windows leaves files. A buffered
# write into the fifth cluster blocks before its copy, and a page fault reads
# that cluster meanwhile: it must not show 0xab. Then a write of eight clusters
# blocks at the last one, and the ones before it must read back meanwhile and
# afterwards. Last, a direct write over a hole and past the end of a second
# file goes on through the page cache and blocks there. For each of $CLUSTERS: vdl_write_stale (C, built by
# make -C tests), then ntfsck -n.
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/vdl.img
BIN=$HARNESS/vdl_write_stale
[ -x "$BIN" ] || { fail "build $BIN on the host first"; exit 0; }
for cs in $CLUSTERS; do
	tag="vdl write stale c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	size=$((64 * cs > 2097152 ? 64 * cs : 2097152))
	python3 -c "import sys; sys.stdout.buffer.write(b'\xab' * $size)" | tee "$M"/f > "$M"/g
	umount "$M"
	python3 "$HARNESS/set_init_size.py" $IMG f 0 || { fail "$tag set_init_size"; continue; }
	python3 "$HARNESS/set_init_size.py" $IMG g 0 || { fail "$tag set_init_size g"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount 2"; continue; }
	unit=$((cs > 4096 ? cs : 4096))
	if "$BIN" "$M/f" $((4 * unit)) "$cs"; then echo "PASS: $tag"; else fail "$tag"; fi
	if "$BIN" "$M/f" $((20 * unit)) "$cs" 7; then echo "PASS: $tag ahead"; else fail "$tag ahead"; fi
	fallocate -p -o $unit -l $unit "$M/g"
	if "$BIN" "$M/g" $((size / 2)) "$cs" $((size / 2 / unit)) $((size / 2 + unit - cs)); then
		echo "PASS: $tag direct"
	else
		fail "$tag direct"
	fi
	umount "$M"
	run_ntfsck $IMG "vdl-c$cs"
done
dmesg_check
echo "### done"
