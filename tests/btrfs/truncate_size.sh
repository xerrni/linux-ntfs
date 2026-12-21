#!/bin/bash
# truncate_size.sh: two truncates at the qgroup limit, in the test VM as root.
# A: a 3000-byte compressed inline file shrunk to 2000 bytes, with the size
#    committed but the zeroed block not written (image copied after
#    START_SYNC/WAIT_SYNC), then shrunk to 1000 at the limit. A failed
#    truncate must leave the size at 2000, not grow it to 3000.
# B: a truncate to the same size of a setuid file with an access ACL and
#    blocks preallocated past EOF, at the limit, by uid 65534. It must not
#    fail after it dropped the preallocation.
#
#   truncate_size.sh SCRATCH_DIR
#
# Example:
#   truncate_size.sh /mnt/t5
set -u
case "${1:-}" in -h|--help|"") sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0;; esac
W=$1; mkdir -p "$W/mnt"; img=$W/a.img; mnt=$W/mnt
rfer() { btrfs qgroup show --raw "$mnt" | awk '$1 == "0/5" { print $2 }'; }
echo "=== A"
truncate -s 1G "$img"; mkfs.btrfs -q -f "$img"
mount -o loop,compress=zlib,max_inline=2048,commit=300 "$img" "$mnt" || exit 1
python3 - "$mnt" <<'PY'
import fcntl, os, struct, sys
m = sys.argv[1]
for h in range(0, 49):
    with open("%s/f%d" % (m, h), "wb") as f:
        f.write(b"\xab" * 3000)
        f.flush(); os.fsync(f.fileno())
os.sync()
for h in range(0, 49):
    os.truncate("%s/f%d" % (m, h), 2000)
fd = os.open(m, os.O_RDONLY)
b = fcntl.ioctl(fd, 0x80089418, b"\0" * 8)	# BTRFS_IOC_START_SYNC
fcntl.ioctl(fd, 0x40089416, b)			# BTRFS_IOC_WAIT_SYNC
PY
cp --sparse=always "$img" "$W/b.img"
umount "$mnt"
mount -o loop,compress=zlib,max_inline=2048 "$W/b.img" "$mnt" || exit 1
btrfs quota enable "$mnt"; btrfs quota rescan -w "$mnt" >/dev/null
bad=0; failed=0; sizes=
for h in $(seq 0 48); do
	f=$mnt/f$h
	s0=$(stat -c %s "$f")
	sync -f "$mnt"
	btrfs qgroup limit $(($(rfer) + h * 4096)) 0/5 "$mnt"
	if truncate -s 1000 "$f" 2>/dev/null; then want=1000; else want=$s0; failed=$((failed + 1)); fi
	s=$(stat -c %s "$f")
	btrfs qgroup limit none 0/5 "$mnt"
	sizes="$sizes $s0:$s"
	[ "$s" = "$want" ] || { bad=$((bad + 1)); echo "BAD headroom $((h * 4096)): size $s0 -> $s, wanted $want"; }
done
echo "sizes before:after$sizes" | cut -c1-200
umount "$mnt"; btrfs check "$W/b.img" > "$W/check" 2>&1 || { echo "BAD btrfs check"; tail -5 "$W/check"; }
echo "RESULT A: $failed truncates failed, bad=$bad"
echo "=== B"
truncate -s 1G "$W/c.img"; mkfs.btrfs -q -f "$W/c.img"; mount -o loop "$W/c.img" "$mnt" || exit 1
btrfs quota enable "$mnt"; btrfs quota rescan -w "$mnt" >/dev/null
f=$mnt/sv
python3 -c "import os,sys; fd=os.open(sys.argv[1],os.O_CREAT|os.O_WRONLY); os.write(fd,b'b'*8192); os.fsync(fd)" "$f"
fallocate -n -o 8192 -l 4096 "$f"
setfacl -m u:1:r "$f"; chmod 6777 "$f"; sync -f "$mnt"
btrfs qgroup limit "$(rfer)" 0/5 "$mnt"
python3 - "$f" <<'PY'
import os, sys
os.setgroups([]); os.setgid(65534); os.setuid(65534)
try:
    os.truncate(sys.argv[1], 8192)
    print("same-size truncate: ok")
except OSError as e:
    print("BAD same-size truncate:", e.strerror)
PY
echo "mode $(stat -c %a "$f"), blocks $(stat -c %b "$f")"
umount "$mnt"
echo "=== end"
