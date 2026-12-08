# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck shell=bash # run by run_guest_script.sh, which sources no shebang
# Guest script (run with run_guest_script.sh): a COW direct write that
# starts on an uncompressed extent goes on across the compressed extents
# after it. It checks v5 of "btrfs: do not split COW direct writes at old
# extent boundaries", which no longer ends the mapping at a compressed
# extent. Without it the write maps only up to the first compressed
# extent, the next mapping starts on one and falls back to buffered IO,
# and the rest of the data is compressed again.
# Setup, on a fresh 1 GiB btrfs on the guest's tmpfs mounted with
# compress=zstd: 4 MiB in 16 chunks of 256 KiB, the even chunks written
# with direct IO (never compressed), the odd ones buffered with
# compressible data and synced (compressed). Then one 4 MiB direct write
# of a compressible pattern over the whole file.
# PASS when no extent of the file is compressed after the rewrite (filefrag
# flag "encoded"), the data reads back right after a cache drop, and btrfs
# check finds nothing; FAIL lines name the counts. A second case runs the
# same rewrite starting on a compressed extent, with the same checks. It
# needs "btrfs: let COW direct writes start on a compressed extent" as
# well: without it that write falls back to buffered IO.
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1200m tmpfs /mnt
IMG=/mnt/btrfs-compressed.img
CHUNK=$((256 << 10))
SIZE=$((16 * CHUNK))

encoded() {	# encoded FILE: "EXTENTS ENCODED" from filefrag -v
	filefrag -v "$1" | awk '/^ *[0-9]+:/ { n++; if (/encoded/) e++ }
		END { printf "%d %d\n", n, e }'
}

run_case() {	# run_case NAME FIRST: FIRST=dio or buf, how chunk 0 is written
	local tag=$1 first=$2 i off before after sum want shift=0
	mark "$tag"
	rm -f $IMG; truncate -s 1G $IMG
	if ! mkfs.btrfs -q -f $IMG >/dev/null ||
	   ! mount -o loop,compress=zstd $IMG "$M"; then
		fail "$tag mkfs/mount"; return
	fi
	: > "$M/f"
	[ "$first" = buf ] && shift=1
	for i in $(seq 0 15); do
		off=$((i * CHUNK))
		if [ $(((i + shift) % 2)) -eq 0 ]; then
			xfs_io -d -c "pwrite -q -S 0x5a -b $CHUNK $off $CHUNK" "$M/f"
		else
			xfs_io -c "pwrite -q -S 0x00 -b $CHUNK $off $CHUNK" \
			       -c "fsync" "$M/f"
		fi || { fail "$tag setup chunk $i"; umount "$M"; return; }
	done
	btrfs filesystem sync "$M"
	before=$(encoded "$M/f")
	if ! xfs_io -d -c "pwrite -q -S 0xab -b $SIZE 0 $SIZE" "$M/f"; then
		fail "$tag rewrite"; umount "$M"; return
	fi
	btrfs filesystem sync "$M"
	after=$(encoded "$M/f")
	sync; echo 3 > /proc/sys/vm/drop_caches
	sum=$(md5sum < "$M/f" | cut -d' ' -f1)
	want=$(head -c $SIZE /dev/zero | tr '\0' '\253' | md5sum | cut -d' ' -f1)
	umount "$M"
	echo "$tag: extents/compressed before ${before% *}/${before#* }, after ${after% *}/${after#* }"
	[ "$sum" = "$want" ] || fail "$tag data differs after the rewrite"
	if btrfs check --readonly $IMG > "$W/btrfs-check-$tag.log" 2>&1; then
		echo "PASS: $tag btrfs check"
	else
		fail "$tag btrfs check (log btrfs-check-$tag.log)"
	fi
	if [ "${before#* }" -lt 8 ]; then
		fail "$tag setup left only ${before#* } compressed extents"
	elif [ "${after#* }" -ne 0 ]; then
		fail "$tag rewrite left ${after#* } compressed extents (the write fell back to buffered IO)"
	else
		echo "PASS: $tag rewrite left no compressed extent (${after% *} extents)"
	fi
}

run_case dio-first dio
run_case compressed-first buf
rm -f $IMG
dmesg_check
echo "### done"
