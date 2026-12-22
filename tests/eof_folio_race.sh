# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a store through a shared
# mapping, made once an extension of the file is visible, must survive, and
# bytes stored past the old end of file before it must not become file data
# (see eof_folio_race.c). The extension is a write, a truncate up,
# fallocate(), the stream write ioctl or a direct write; the store goes through a mapping
# with a read-only or a writable PTE; the old end of file and the
# extension sit in three places in the page. ntfs-next loses the store in
# almost every round of the writable-PTE cases. For each of $CLUSTERS: a
# fresh 64 MiB volume mounted with streams_interface=windows, every case for
# $RACE_SECONDS seconds (default 1), ntfsck -n. Then a dmesg check.
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/eof-folio-race.img
BIN=$HARNESS/eof_folio_race
[ -x "$BIN" ] || { fail "build $BIN on the host first"; exit 0; }
for cs in $CLUSTERS; do
	tag="eof folio race c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 64M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop,streams_interface=windows $IMG "$M" || { fail "$tag mount"; continue; }
	for op in write truncate falloc stream; do
		for mode in twomap onemap; do
			for layout in mid sector pageedge; do
				"$BIN" "$M" $op $mode $layout "${RACE_SECONDS:-1}" |
					sed "s/eof folio race/$tag/"
				[ "${PIPESTATUS[0]}" -le 1 ] || fail "$tag $op $mode $layout: helper error"
			done
		done
	done
	for mode in twomap onemap; do
		"$BIN" "$M" direct $mode mid "${RACE_SECONDS:-1}" | sed "s/eof folio race/$tag/"
		[ "${PIPESTATUS[0]}" -le 1 ] || fail "$tag direct $mode: helper error"
	done
	umount "$M"
	run_ntfsck $IMG "eof-folio-race-c$cs"
done
rm -f $IMG
dmesg_check
echo "### done"
