# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck shell=bash # run by run_guest_script.sh, which sources no shebang
# Guest script (run with run_guest_script.sh): an MFT record without an
# attribute list whose only $DATA segment starts past vcn 0 is malformed
# (a split attribute needs an attribute list), and ntfs3 must refuse the
# file instead of taking that segment for the first one. Files written by
# ntfs-3g, then their $DATA moved to start at vcn 16:
#  S1 a normal file
#  S2 a compressed file (compression unit 4, which ntfs-3g also writes into
#     the later segments of compressed attributes)
# PASS when stat() of the file fails on ntfs3, FAIL when ntfs3 loads it.
# shellcheck disable=SC1091 # guest_lib.sh is in $HARNESS, set at run time
. "$HARNESS/guest_lib.sh"
cs=4096
img=$W/seg-$cs.img; rm -f "$img"; truncate -s 64M "$img"
mkntfs -F -Q -q -c $cs "$img" >/dev/null 2>&1 || { fail "mkntfs"; exit; }
records() {	# records IMG PATH: MFT numbers holding attributes of PATH
	"$NTFSINFO" -F "$2" "$1" | sed -n 's/.*from mft record \([0-9]*\) .*/\1/p' | sort -un
}

mount_drv ntfs-3g "$img" rw || { fail "ntfs-3g mount"; exit; }
head -c 65536 /dev/urandom > "$M/s1-plain.bin"
mkdir "$M/comp" && setfattr -h -v 0x00000810 -n system.ntfs_attrib_be "$M/comp"
python3 -c 'import sys; open(sys.argv[1], "w").write("compressible text " * 4000)' \
	"$M/comp/s2-comp.txt"
umount "$M"

# move_data IMG MFTNO VCN: give the $DATA segment of record MFTNO lowest vcn
# VCN and shift its highest vcn by as much (the runs stay as they are)
move_data() {
	python3 - "$@" "$HARNESS" <<'PY'
import struct, sys
img, mftno, vcn = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
sys.path.insert(0, sys.argv[4])
from dump_attr_headers import geometry
with open(img, "r+b") as f:
    cs, mft_lcn, rs = geometry(f)
    # a new volume: $MFT is still in one piece
    off = mft_lcn * cs + mftno * rs
    f.seek(off)
    rec = bytearray(f.read(rs))
    if rec[:4] != b"FILE" or struct.unpack_from("<I", rec, 0x2c)[0] != mftno:
        sys.exit(f"record {mftno} not at {off:#x}")
    usa_ofs, usa_cnt = struct.unpack_from("<HH", rec, 4)
    usn = rec[usa_ofs:usa_ofs + 2]
    for i in range(1, usa_cnt):
        p = i * 512 - 2
        rec[p:p + 2] = rec[usa_ofs + 2 * i:usa_ofs + 2 * i + 2]
    a = struct.unpack_from("<H", rec, 0x14)[0]
    while struct.unpack_from("<I", rec, a)[0] != 0xffffffff:
        typ, alen = struct.unpack_from("<II", rec, a)
        if typ == 0x80 and rec[a + 8] and rec[a + 9] == 0:
            svcn, evcn = struct.unpack_from("<qq", rec, a + 0x10)
            struct.pack_into("<qq", rec, a + 0x10, svcn + vcn, evcn + vcn)
            print(f"record {mftno}: $DATA vcns {svcn}-{evcn} -> {svcn + vcn}-{evcn + vcn}")
            break
        a += alen
    else:
        sys.exit(f"record {mftno}: no non-resident unnamed $DATA")
    for i in range(1, usa_cnt):
        p = i * 512 - 2
        rec[usa_ofs + 2 * i:usa_ofs + 2 * i + 2] = rec[p:p + 2]
        rec[p:p + 2] = usn
    f.seek(off)
    f.write(rec)
PY
}

for f in /s1-plain.bin /comp/s2-comp.txt; do
	mapfile -t recs < <(records "$img" "$f")
	if [ "${#recs[@]}" != 1 ]; then
		fail "$f: in ${#recs[@]} MFT records, expected one (no attribute list)"
		continue
	fi
	move_data "$img" "${recs[0]}" 16 || fail "$f: moving \$DATA"
	python3 "$HARNESS/dump_attr_headers.py" "$img" "${recs[0]}" | grep -E "^record|\\\$DATA"
done

mount_drv ntfs3 "$img" ro || { fail "mount ntfs3"; exit; }
for f in /s1-plain.bin /comp/s2-comp.txt; do
	if out=$(stat -c %s "$M$f" 2>&1); then
		fail "ntfs3 loads $f although its \$DATA starts at vcn 16 without an attribute list (size $out)"
	else
		echo "PASS: ntfs3 refuses $f: $out"
	fi
done
umount "$M"
dmesg | grep -E "ntfs3\(" | grep -v "volume version\|put_super" | tail -10
dmesg_check
echo "### done"
