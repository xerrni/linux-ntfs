#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Benchmark ntfsdefrag on a mounted and an unmounted volume against rewriting
# whole files, in QEMU, on disks throttled to the speed of a hard disk.
#
#   tests/bench_online_defrag.sh KERNEL_BUILD_DIR WORKDIR IMAGE [WAY...]
#
# IMAGE is a fragmented NTFS image; every WAY (online, offline, rewrite, load;
# default all, "+c" adds -c, see bench_online_defrag.py) gets a copy of its own.
# NTFSDEFRAG and NTFSCK name the tools (default: found in PATH). IOPS (125) and
# BPS (150000000) are the limits of each disk: 125 requests a second stand for
# the 8 ms a hard disk needs to get to another place. RUNS (1) repeats it all.
# MEM, SMP and TIMEOUT go to vm/run_vm.sh. Results: WORKDIR/bench-results.jsonl.
#
# Example:
#   RUNS=3 tests/bench_online_defrag.sh ../build-ntfs /var/tmp/bench aged.img online rewrite
set -euo pipefail
case "${1:-}" in -h|--help|"") sed -n '3,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0;; esac
here=$(cd "$(dirname "$0")" && pwd)
build=$(realpath "$1"); work=$(realpath -m "$2"); image=$(realpath "$3"); shift 3
ways=("$@"); [ ${#ways[@]} -gt 0 ] || ways=(online offline rewrite load)
mkdir -p "$work/bin"
cp "${NTFSDEFRAG:-$(command -v ntfsdefrag)}" "$work/bin/ntfsdefrag"
cp "${NTFSCK:-$(command -v ntfsck)}" "$work/bin/ntfsck"
trap 'rm -f "$work"/disk-*.img' EXIT
for ((run = 1; run <= ${RUNS:-1}; run++)); do
	args=
	for i in "${!ways[@]}"; do
		cp --reflink=auto --sparse=always "$image" "$work/disk-$i.img"
		args+=" -drive file=$work/disk-$i.img,format=raw,if=virtio,cache=unsafe"
		args+=",throttling.iops-total=${IOPS:-125},throttling.bps-total=${BPS:-150000000}"
	done
	python3 - "$work" "$run" "$(basename "$image")" "${ways[@]}" <<'PY'
import json, sys
work, run, image, *ways = sys.argv[1:]
json.dump({"ntfsdefrag": f"{work}/bin/ntfsdefrag", "ntfsck": f"{work}/bin/ntfsck", "ways": ways,
           "tag": {"run": int(run), "image": image}}, open(f"{work}/bench.json", "w"))
PY
	KERNEL="$build/arch/x86/boot/bzImage" \
		MODULES="$build/modroot/lib/modules/$(cat "$build/include/config/kernel.release")" \
		SCRIPT="$here/bench_online_defrag.py" MEM=${MEM:-4G} SMP=${SMP:-4} \
		TIMEOUT=${TIMEOUT:-1800} QEMU_ARGS="$args" "$here/../vm/run_vm.sh" "$work"
done
