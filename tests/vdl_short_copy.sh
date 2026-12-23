# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): a buffered write into clusters
# that are allocated past the initialized size stops its copy inside a block,
# because a page of its source has gone, and the folio is written back and
# dropped before it goes on. What it had copied must still be there afterwards.
# For each of $CLUSTERS: vdl_short_copy (C, built by make -C tests) with
# $ROUNDS writes (default 1500), then ntfsck -n.
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
mountpoint -q /mnt || mount -t tmpfs -o size=1g tmpfs /mnt
IMG=/mnt/vdl-short.img
BIN=$HARNESS/vdl_short_copy
[ -x "$BIN" ] || { fail "build $BIN on the host first"; exit 0; }
rounds=${ROUNDS:-1500}
for cs in $CLUSTERS; do
	tag="vdl short copy c$cs"
	mark "$tag"
	rm -f $IMG; truncate -s 128M $IMG
	mkntfs -F -Q -q -c "$cs" $IMG >/dev/null 2>&1 || { fail "$tag mkntfs"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount"; continue; }
	python3 -c "import sys; sys.stdout.buffer.write(b'\xab' * ($rounds + 64) * 4096)" > "$M"/f
	umount "$M"
	python3 "$HARNESS/set_init_size.py" $IMG f 0 || { fail "$tag set_init_size"; continue; }
	mount -i -t ntfs -o loop $IMG "$M" || { fail "$tag mount 2"; continue; }
	"$BIN" "$M/f" "$rounds"
	case $? in
	0) echo "PASS: $tag" ;;
	3) echo "SKIP: $tag: no copy stopped inside a block" ;;
	*) fail "$tag" ;;
	esac
	umount "$M"
	run_ntfsck $IMG "vdl-short-c$cs"
done
rm -f $IMG
dmesg_check
echo "### done"
