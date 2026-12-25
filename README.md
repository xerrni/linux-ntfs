# linux-ntfs tests

Tests for the Linux NTFS drivers: the read-write `fs/ntfs` driver
(linkinjeon/ntfs.git, branch `ntfs-next`) and `fs/ntfs3`. Each test boots a
kernel you built in QEMU, makes NTFS volumes, drives the driver into a known
bug and checks the data, the on-disk metadata (`ntfsck`) and the kernel log
(KASAN, lockdep, UBSAN).

Most tests are reproducers of driver bugs: they fail on a kernel without the
fix and pass with it. `tests/expected/ntfs-next.txt` lists what plain
ntfs-next is expected to give, and CI flags any test whose result changes.

## What you need

- x86-64 Linux with KVM access (`/dev/kvm`); root is not needed.
- QEMU (`qemu-system-x86_64`), gcc with a static libc (the VM's init program
  is linked statically), make, cpio, python3, zstd and xz.
- What a kernel build needs (bc, bison, flex, libelf, openssl headers);
  ccache is used when installed.
- ntfs-3g for `mkntfs` and the FUSE driver (several tests cross-check with
  it; Arch Linux ships `mkntfs` in its own `ntfsprogs` package), xfsprogs
  for `xfs_io` and attr for `setfattr`.
- ntfsprogs-plus (<https://github.com/ntfsprogs-plus/ntfsprogs-plus>) for
  `ntfsck` and `ntfsinfo`, in `PATH` or named by `NTFSCK` and `NTFSINFO`.
  The expected results were made with ntfs-3g's mkntfs; install
  ntfsprogs-plus under its own prefix if its mkntfs should not take over.
- An xfstests checkout with fsx built (`XFSTESTS=/path/to/xfstests`) for
  `fsx_parallel`, which fails without it (leave it out with
  `SKIP=fsx_parallel.sh`); `make configure && ./configure && make -C lib &&
  make -C ltp fsx` builds only fsx, as CI does. The crash suite also needs
  `src/log-writes/replay-log` from a full xfstests build.
- For `fstests_batch`: a full xfstests build (`FSTESTS=/path/to/xfstests`)
  of the commit in `fstests/base` with `git am fstests/patches/*.patch` on
  top (fstests tests not merged upstream yet, and FSTYP=ntfs support), and
  ntfsprogs-plus installed with its `mkfs.ntfs` and `fsck.ntfs` links.

Debian or Ubuntu (Ubuntu 26.04 is tested in CI):

```bash
sudo apt install qemu-system-x86 gcc make libc6-dev cpio python3 zstd xz-utils \
    bc bison flex libelf-dev libssl-dev ccache perl kmod dwarves ntfs-3g xfsprogs \
    autoconf automake libtool pkg-config libblkid-dev uuid-dev libgnutls28-dev \
    libgcrypt20-dev git attr xfslibs-dev libacl1-dev
```

Arch Linux (tested in CI):

```bash
sudo pacman -S --needed qemu-base gcc make cpio python zstd xz bc bison flex libelf \
    openssl ccache perl kmod pahole ntfs-3g ntfsprogs xfsprogs autoconf automake libtool pkgconf \
    util-linux-libs gnutls libgcrypt git attr acl
```

ntfsprogs-plus from source:

```bash
git clone --depth 1 https://github.com/ntfsprogs-plus/ntfsprogs-plus.git
cd ntfsprogs-plus && ./autogen.sh && ./configure --prefix=/opt/ntfsprogs-plus && make && sudo make install
export NTFSCK=/opt/ntfsprogs-plus/sbin/ntfsck NTFSINFO=/opt/ntfsprogs-plus/bin/ntfsinfo
```

The guest mounts the host's root file system read-only over virtio-9p and
runs the host's own tools (PATH /usr/local/sbin, /usr/local/bin, /usr/bin,
/usr/sbin), so whatever is installed on the host is what the tests use.
`vm/build_kernel.sh` builds in a private mount namespace so ccache results
are shared between source trees; where unprivileged user namespaces are
blocked (Ubuntu 24.04: `kernel.apparmor_restrict_unprivileged_userns=1`) it
builds in place instead.

## Quick start

```bash
git clone --depth 1 --branch ntfs-next https://git.kernel.org/pub/scm/linux/kernel/git/linkinjeon/ntfs.git ../ntfs
vm/build_kernel.sh ../ntfs ../build-ntfs debug
tests/run_reproducers.sh ../build-ntfs /var/tmp/repro | tee /var/tmp/repro.txt
tests/compare_results.py tests/expected/ntfs-next.txt /var/tmp/repro.txt
```

One test:

```bash
tests/run_reproducers.sh ../build-ntfs /var/tmp/repro short_write_size.sh
```

Each test leaves `WORKDIR/<test>/shell.log` (the guest script under `bash
-x`) and `console.log` (the kernel log). `CLUSTERS="512 4096"` limits the
cluster sizes; `MEM`, `SMP` and `TIMEOUT` size the VM; `JOBS=4` runs four
VMs at once. Every script prints
its usage with `--help`.

## Layout

| Path | What |
|---|---|
| `vm/build_kernel.sh` | builds a kernel for the VM: virtio, 9p, loop and ntfs built in, ntfs3 as a module; `debug` adds KASAN, lockdep, UBSAN |
| `vm/run_vm.sh`, `vm/init.c`, `vm/vm_shell.py` | boot the kernel in QEMU and run a guest script as root |
| `vm/apply_patches.sh` | applies lore series (b4), mbox or diff files by URL, or local files to a kernel tree as commits |
| `vm/check_patches.sh` | per-commit gcc/clang W=1, sparse and checkpatch of a patch series, reporting only what each commit adds |
| `tests/run_reproducers.sh` | runs the reproducers and prints one line per test |
| `tests/run_guest_script.sh` | runs one guest script |
| `tests/run_kernel_tests.sh` | the Python suites for the online defragmentation ioctls (`SUITE=move`, `online`, `crash`) |
| `tests/*.sh` | the guest scripts (reproducers) |
| `tests/*.c` | C helpers, built by `make -C tests` |
| `tests/*.py` | helpers; `ntfsdefrag.py` is an independent NTFS parser and offline defragmenter the suites use to check images |
| `patches/` | proposed kernel fixes the tests were checked against, ready for `vm/apply_patches.sh` |

## Tests

| Test | Checks |
|---|---|
| aio_dio_partial | an O_DIRECT write into reserved clusters that fails part way (source unmapped), asynchronous and synchronous, leaves no old disk contents readable |
| dio_append | direct appends of every shape show readers no old disk contents and leave the right data and size |
| dio_unaligned_hole | an O_DIRECT write that is not aligned to the logical block size fails with EINVAL and changes nothing, in allocated clusters, a hole and past the end of the file |
| delalloc_accounting | free space reported by statfs() while delayed allocations are pending, after truncate, unlink and remount |
| delalloc_alloc_failure | a cluster allocation that fails with ENOMEM keeps other files' delalloc reservations |
| delalloc_falloc_leak | punching, collapsing or truncating a range that a failed writeback left delalloc gives its reservation back, checked after every failure (fault injection); fails on ntfs-next |
| delalloc_leak_edges | a failed write releases its reservation also when iomap hands a clean cluster at EOF over in two parts (1 KiB and 2 KiB clusters) and when its rollback drops a zeroed cluster below a KEEP_SIZE preallocation |
| delalloc_failed_write | a failed buffered write into a hole releases its reservation |
| delalloc_partial_fail | a failed unaligned write into a hole leaves at most its two zeroed edge clusters allocated, also with 1 KiB and 2 KiB clusters, and no old data |
| delalloc_st_blocks | st_blocks with delayed allocation matches what it is after writeback and remount |
| attr_st_blocks | st_blocks of a file does not change when a large extended attribute grows |
| delalloc_rollback_failure | a failed buffered write whose rollback fails part way (injected ENOMEM in its zeroing or its initialized size update) releases the delalloc clusters whose folios the rollback dropped |
| ntfs_punch_hole_errors | a hole punch (fallocate PUNCH_HOLE, and a compressed overwrite with zeroes) that fails at any fault site leaves the file as it was, the same before and after a remount; needs the debug flavour |
| ntfs_falloc_zero_failure | a fallocate() whose zeroing fails (dm-flakey write errors) leaves the hole reading as zeroes, not the old contents of the new clusters |
| ntfs_compressed_past_2g | a write to part of a compression block at and past 2 GiB keeps the rest of the block |
| old_version_hole | a hole on an NTFS 1.2 volume survives a rewrite of the mapping pairs (LCN -1 on disk) |
| memory_failure_stale | a memory error in a dirty page of a new cluster does not show what the cluster held before; KNOWN when the cluster was allocated already |
| too_many_clusters | a volume with 2^32 clusters or more does not mount |
| insert_range_overflow | FALLOC_FL_INSERT_RANGE of almost LLONG_MAX bytes keeps the zeroing of a delalloc cluster before it that is dirty only in part |
| ntfs_compressed_small_file | a store through a mapping older than the compressed flag is refused, and a failed write (injected ENOMEM) that moves a small compressed file out of its MFT record keeps the old data |
| ntfs_compressed_short_alloc | a file with a few clusters allocated by fallocate() cannot be compressed, or takes compressed writes without damage |
| compressed_short_copy | a write to a compressed file whose source becomes unreadable during the copy does not store uninitialized pages, and one that runs out of space returns what it wrote |
| ntfs_compressed_reread | a compressed file reads back what was written last after its page cache is dropped, and not what its clusters held before |
| ntfs_damaged_mft_runlist | a volume whose $MFT cannot be mapped completely does not mount |
| ntfs_readdir_error | reading a directory with a damaged index block ends in an error, not as if the directory were complete |
| ntfs_readdir_user_buffer | getdents() into a mapping of a file in the same directory does not deadlock with fsync() of that file; a directory reads completely with any buffer size, from saved positions, and while the next names are deleted |
| ntfs_compressed_gap | a write past the initialized size of a compressed file leaves zeroes before it, whatever the clusters there hold; a small resident compressed file gets one compression block of allocated size, not 4 GiB |
| ntfs_compressed_xattr_race | compressed writes hold mrec_lock while they replace the attribute list that getxattr() in other processes walks (KASAN) |
| truncate_shrink_failure | a shrinking truncate that fails part way (injected ENOMEM in the shrink) leaves a file that loads after a remount, with the old or the new size and its data below the new size |
| delalloc_tail_zero_failure | a short buffered write whose zeroing of the rest of its cluster fails (injected ENOMEM) makes the next fsync() fail, and does not make the volume read-only with errors=remount-ro |
| delalloc_partial_cluster | a cluster that a short buffered write could not zero to its end (injected ENOMEM) shows no old disk contents after later writes dirtied one block of each of its pages |
| delalloc_error_rewrite | after a cluster that writeback could not allocate (injected ENOMEM), 64 MiB of later writes reach the disk once, and the failed cluster, moved by an inserted range, shows no old disk contents |
| delalloc_writeback_error | a cluster that writeback could not allocate (injected ENOMEM) shows no old disk contents after a later 512-byte write to each of its pages |
| delalloc_zero_race | writes into holes racing with FIEMAP_FLAG_SYNC writeback never expose old disk contents |
| hole_fill_stale | direct I/O writes and write faults into holes never expose old disk contents |
| short_copy_stale | a buffered write whose copy stops inside a cluster leaves the rest of it zeroed |
| short_write_size | a write that runs out of space does not leave the file size past the bytes written |
| keep_size_short_write | a short write keeps space preallocated with FALLOC_FL_KEEP_SIZE |
| killed_short_write | a writer killed by SIGKILL during its copy (userfaultfd) leaves zeroes, not old data |
| killed_short_write_wb | the same with writeback of the write's first page while the copy is blocked, so the write's clusters are allocated before the kill |
| short_copy_wb_drop | not run by default, needs patches/debug-short-copy-delay.diff (debug-short-copy-delay-v6.diff on part 1 v6): a buffered write whose copy stops 512 bytes into a page, in its first or second cluster, written back and dropped from the page cache before its ->iomap_end(), leaves the rest of the cluster zeroed |
| writeback_alloc_time | timing, not run by default: fsync() time and extent count of a 384 MiB buffered write into new space, contiguous and in 64 KiB free-space pieces, at 512 B, 4 KiB and 64 KiB clusters (run on the fast flavour) |
| killed_write_mmap | a killed writer on a file with data past its initialized size, with a shared mapping made meanwhile: neither old data nor the mapped page's data lost |
| stale_write_mapping | a buffered write whose delalloc mapping was allocated and its page reclaimed while its copy was blocked keeps a byte stored meanwhile through a shared mapping |
| init_extend_stale | a buffered write that raises initialized_size over a delalloc cluster with one dirty block does not let a page fault read the cluster's old data while its copy is blocked and writeback allocated the cluster |
| collapse_whole_fragmented | collapse range over a whole fragmented file removes its extent records, so that deleting it does not free clusters of other files |
| stream_leak_dirty_runlist | deleting a file right after writeback allocated its clusters also frees its named streams |
| compressed_disable_sparse | a compressed file can be written with the mount option disable_sparse and loses no clusters |
| compressed_old_eof_data | old bytes past the end of a compressed file, in its last block, do not become file data |
| vdl_short_copy | a buffered write past the initialized size whose copy stops inside a block, with the folio written back and dropped before it goes on, keeps what it has copied |
| vdl_write_stale | a buffered write into a cluster past the initialized size of a file (as Windows leaves them) does not let a page fault read the cluster's old data while its copy is blocked, also when a direct write goes on through the page cache; fails on ntfs-next and with the delalloc series |
| zero_gap_race | the zeroing of the gap before a write past the end of a file keeps the bytes before an unaligned old end, also when their cluster is written back and dropped meanwhile |
| mmap_eof_extend | bytes stored through a shared mapping past the end of file, in its page, read back as zeroes after a write past the page, a write inside the page, a write inside the mft record of a resident file, a truncate or fallocate() grows the file, right away and after a remount; ext4 with 1 KiB blocks as a control |
| mmap_store_after_extend | a store through a shared mapping into the page that held the end of file, made after a write or a truncate grew the file, must reach the disk; old sizes 1, 1000 and 2048 bytes, checked right away and after a remount; ext4 with 1 KiB blocks as a control. Fails on ntfs-next at 512 B clusters when a write grows the file |
| compressed_flag_dio_race | a direct write to an empty file, racing with setxattr() setting the compression flag, still raises the size of the file when it succeeds; 512-byte and 4 KiB clusters, 15 seconds each |
| falloc_resident | fallocate() of a small file works after a truncate to 0 dropped clusters that writeback had just allocated |
| resident_grow_reader | write(), truncate(), fallocate() or a stream write that moves a small file out of its MFT record does not fail with EBUSY while others drop its page cache |
| stream_falloc_fault | fallocate() of holes in a named stream, every allocation of the call failing once, loses no clusters after a sync or an fsync(); ntfs-next loses them in about 21 of 31 places |
| truncate_delalloc_fault | a shrinking truncate of data that is not on disk yet gives its reservation back exactly once, with every allocation of the call failing once; ntfs-next loses it also when nothing fails |
| eof_folio_race | a store through a shared mapping, made once a write, truncate up, fallocate() or the stream write ioctl visibly grew the file, survives, and bytes stored past the old end of file before it read as zeroes; through a mapping with a read-only and one with a writable PTE, three layouts in the page, one second per case. ntfs-next loses the store in almost every writable-PTE round |
| delalloc_error_append | data that writeback could not store stays in the page cache when the next write goes into the same cluster, and reaches the disk with it (clusters up to a page) |
| delalloc_error_space | after writeback failed to allocate a cluster, a range that fallocate() covered still takes a write on a full volume, and a buffered read of a failed direct write returns what a direct read does |
| delalloc_error_write_race | two processes write and fsync() numbered records into the same folios as a third one whose cluster allocations fail; every record that an fsync() without an error acknowledged is on the disk after a remount |
| delalloc_reserve_race | 8 processes filling holes of their own files one cluster at a time, half with buffered writes and half with fallocate(), on a volume with about 32 free clusters must not get more clusters than were free, and fsync() must not fail; rounds for 15 s per cluster size. Fails on ntfs-next within a few rounds |
| stale_wb_race | writeback does not write through a mapping cached before collapse/insert range, punch hole or truncate |
| stale_wb_pass | what is punched and written again while one writeback pass over a 64 MiB file is under way is not written to the clusters that the punch freed; loses data within a few rounds on ntfs-next |
| writeback_fragmented_cost | fsync time of a dirty file, contiguous versus 4000 extents (measurement, not pass/fail; not run by default) |
| ntfs_compressed_* | compressed files and directories: fragmented free space, directory operations, stage-by-stage cross-checks with ntfs-3g and ntfs3, reservations and error paths |
| ntfs_compressed_short_runlist | writes to a compressed file on a damaged volume, whose mapping pairs end after the first cluster of a block, fail with EIO or read back right |
| ntfs_compressed_enospc_race | of four compressed writes that compete for the last 40 free clusters, the two that fit always succeed |
| sparse_cu_* | sparse files with unusual compression unit values, including crafted images |
| slab_cache_names | slab cache names stay unique with both NTFS drivers loaded |
| fsx_parallel | xfstests' fsx, 4 instances of 40000 operations in parallel on each cluster size, then ntfsck |
| fstests_batch | the fstests in fstests/patches (generic/816 to 818) with FSTYP=ntfs, one section per cluster size 512, 4096 and 65536; one PASS or FAIL line per test and section, results in fstests-results/ |
| fstests_iomap | fstests on XFS and ext4 (ext4 mounted with buffered_iomap), 1k and 4k blocks, for the iomap buffered write path; not run by default, only when named (an hour or more per two sections; FSTESTS_SECTIONS picks sections) |
| fstests_btrfs | fstests on btrfs with 16K and 64K nodes for the truncate, setattr and qgroup patches: the qgroup and setuid tests and those of fstests/patches; not run by default, only when named |
| btrfs_truncate | btrfs truncates that fail at the qgroup limit or with an injected allocation failure keep the file's size and data or truncate it (tests/btrfs/); not run by default, only when named |
| ntfs3_extent_records, ntfs3_readdir_large | fs/ntfs3: attribute lists and extents, large directories (need fs/ntfs3 built as configured by build_kernel.sh) |

The suites run by `tests/run_kernel_tests.sh` need a kernel with the fs/ntfs
online defragmentation series (`NTFS_IOC_MOVE_RANGE`, `FS_IOC_GETFSMAP`);
`SUITE=online` also needs an `ntfsdefrag` build (`NTFSDEFRAG`, and
`NTFSDEFRAG_FI` for its fault-injection build).

## Testing a kernel or patches on GitHub

The `test-kernel` workflow builds any kernel, with any patches on top, and
runs the reproducers on it, with nothing installed locally. On the
repository's Actions tab pick test-kernel, then Run workflow, and fill in
what you need; every field has a working default (plain ntfs-next, every
reproducer, Ubuntu 26.04, debug kernel):

- repo and ref: a kernel git repository and a branch, tag or commit id in it;
- patches: applied in order, separated by spaces; each is a lore link or
  message id (b4 fetches the whole series), the URL of an mbox or diff file,
  or a path in this repository such as `patches/v8-zero-for-a-killed-writer.diff`;
- tests: reproducer names, `.sh` optional; empty runs all of them;
- distro and flavour: Ubuntu 26.04, Arch Linux or both; debug or fast kernel.

The same from a shell, here v8 of the short write fix plus the proposed
change on top of it:

```bash
gh workflow run test-kernel.yml -R xerrni/linux-ntfs \
    -f patches="https://lore.kernel.org/all/20261120023504.4134966-1-zhanxusheng1024@gmail.com/ patches/v8-zero-for-a-killed-writer.diff" \
    -f tests="killed_write_mmap short_write_size"
```

Starting a run needs write access to the repository, so in a fork first
enable Actions on the fork's Actions tab. The run's summary page shows the
commits tested and one result line per test; the guest logs are an artifact
of the run. A run with five tests took five minutes at the time of writing.
Locally the same steps are `vm/apply_patches.sh`,
`vm/build_kernel.sh` and `tests/run_reproducers.sh`.

## CI

`.github/workflows/ci.yml` lints on Arch Linux, Fedora, Debian testing and
Ubuntu 26.04 on every push and pull request. The Ubuntu lint job also runs
`shellcheck -x vm/*.sh tests/*.sh`, which must stay clean: a warning kept
on purpose gets `# shellcheck disable=SCxxxx # <reason>` above its line.
`.shellcheckrc` only says that the guest scripts, which have no shebang,
are bash and that sourced files sit next to the script. The `ntfs-next` jobs build
ntfs-next as a debug kernel and run the reproducers under KVM on Arch Linux
and on Ubuntu 26.04, split over four runners per distribution. The results
job of each distribution fails when a result differs from
`tests/expected/ntfs-next.txt`: a regression, or a fix that reached
ntfs-next (then update the file). It runs on pushes to master, on pull
requests, weekly and by hand (workflow_dispatch); changes to Markdown files
alone start nothing. Each runner uploads its test logs as an artifact. At the
time of writing a run with a warm compiler cache takes 15 minutes, most of it
ntfs_compressed_stages, whose run time varies between 5 and 11 minutes from
runner to runner.

## Licence

GPL-2.0-or-later (see `LICENSE`; each file carries an SPDX line), so the
tests can move into xfstests, kernel selftests or ntfsprogs-plus unchanged.
