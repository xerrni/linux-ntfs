// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * A buffered write into a hole below initialized_size whose copy from user
 * space stops 512 bytes into the last page of its first cluster (or into
 * its page, with clusters smaller than a page): the source buffer's next
 * page is PROT_NONE.  The folios were read before, so they are uptodate and
 * iomap keeps the short copy: one block of the page is dirty.  Before the
 * write's ->iomap_end() runs, the parent writes the range back with
 * sync_file_range() and drops it with fadvise(DONTNEED).  Writeback
 * allocates the whole cluster, and the rest of the cluster must still read
 * as zeroes afterwards, not as the old contents of the reused clusters.
 *
 * With "second" as the third argument, the write covers two clusters (or
 * pages) and the copy stops 512 bytes into the last page of the second.
 * iomap marks that page dirty before ->put_folio() records how far the
 * copy got, so writeback of the first page meanwhile can map both clusters.
 *
 * Both windows are narrow.  A debug patch for the kernel
 * (patches/debug-short-copy-delay.diff) makes a writer named "ntfs_shortwb"
 * sleep 3 s in ->put_folio() after a copy that ends inside a page, and 3 s
 * before ->iomap_end() after a short copy; without it the test passes by
 * luck.  The parent's sync_file_range() runs during the first sleep and
 * waits for the folio, its fadvise(DONTNEED) during the second.
 *
 * Usage: short_copy_wb_drop FILE CLUSTER_SIZE [second]
 * Exit status 0 when the cluster reads back right, 1 on wrong data, 2 on
 * a setup error.
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static void die(const char *what)
{
	perror(what);
	exit(2);
}

int main(int argc, char **argv)
{
	long cs, pg = sysconf(_SC_PAGESIZE);
	size_t unit, size, copy, len, map, i, resident = 0;
	unsigned char *data, *buf, *src, *vec;
	int fd, status, bad = 0, wrong = 0;
	off_t off;
	pid_t pid;

	if (argc < 3 || argc > 4 || (argc == 4 && strcmp(argv[3], "second")))
		return 2;
	cs = atol(argv[2]);
	unit = cs > pg ? cs : pg;
	size = 32 * unit;
	off = 8 * unit;
	len = argc == 4 ? 2 * unit : unit;
	/* the copy stops 512 bytes into the last page of the write */
	copy = len - pg + 512;

	fd = open(argv[1], O_RDWR | O_CREAT | O_TRUNC, 0644);
	if (fd < 0)
		die("open");
	data = malloc(size);
	if (!data)
		die("malloc");
	memset(data, 0xab, size);
	if (pwrite(fd, data, size, 0) != (ssize_t)size || fsync(fd))
		die("fill");
	/* free the clusters with the old data in them, keep the size */
	if (ftruncate(fd, 0) || ftruncate(fd, size))
		die("truncate");
	if (pwrite(fd, "\1", 1, size - 1) != 1)	/* initialized_size = size */
		die("last byte");
	/* read the hole, so that the folios are uptodate */
	if (pread(fd, data, len, off) != (ssize_t)len)
		die("pread hole");

	/* source: COPY readable bytes, then a PROT_NONE page */
	map = (copy + pg - 1) / pg * pg + pg;
	buf = mmap(NULL, map, PROT_READ | PROT_WRITE,
		   MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if (buf == MAP_FAILED)
		die("mmap");
	src = buf + map - pg - copy;
	memset(src, 0x5c, copy);
	if (mprotect(buf + map - pg, pg, PROT_NONE))
		die("mprotect");

	pid = fork();
	if (pid < 0)
		die("fork");
	if (!pid) {
		ssize_t ret;

		/* the debug patch delays ->iomap_end() for this name only */
		prctl(PR_SET_NAME, "ntfs_shortwb");
		ret = pwrite(fd, src, len, off);
		if (ret != (ssize_t)copy) {
			fprintf(stderr, "write returned %zd, expected %zu\n",
				ret, copy);
			_exit(1);
		}
		_exit(0);
	}
	/* the short copy takes microseconds, the delay 3 s */
	usleep(1000000);
	if (sync_file_range(fd, off, len, SYNC_FILE_RANGE_WAIT_BEFORE |
			    SYNC_FILE_RANGE_WRITE |
			    SYNC_FILE_RANGE_WAIT_AFTER))
		die("sync_file_range");
	if (posix_fadvise(fd, off, len, POSIX_FADV_DONTNEED))
		die("fadvise");
	vec = malloc(len / pg);
	void *fmap = mmap(NULL, len, PROT_READ, MAP_SHARED, fd, off);
	if (!vec || fmap == MAP_FAILED || mincore(fmap, len, vec))
		die("mincore");
	for (i = 0; i < len / pg; i++)
		resident += vec[i] & 1;
	munmap(fmap, len);
	struct stat stb;
	if (fstat(fd, &stb))
		die("fstat");
	printf("during the delay: %lld blocks allocated, %zu of %zu pages cached\n",
	       (long long)stb.st_blocks, resident, len / pg);
	waitpid(pid, &status, 0);
	if (!WIFEXITED(status) || WEXITSTATUS(status)) {
		fprintf(stderr, "writer failed\n");
		return 2;
	}

	if (fsync(fd))
		die("fsync");
	int dc = open("/proc/sys/vm/drop_caches", O_WRONLY);
	if (dc < 0 || write(dc, "3\n", 2) != 2)
		die("drop_caches");
	close(dc);
	if (pread(fd, data, size, 0) != (ssize_t)size)
		die("pread");
	/* 0x5c where the copy went, 0x00 elsewhere, never the old 0xab */
	for (i = 0; i < size; i++) {
		unsigned char want = 0;

		if (i >= (size_t)off && i < off + copy)
			want = 0x5c;
		else if (i == size - 1)
			want = 1;
		if (data[i] == want)
			continue;
		if (data[i] == 0xab && !bad++)
			printf("old data at %zu (cluster %zu)\n", i, i / cs);
		else if (data[i] != 0xab && !wrong++)
			printf("byte %zu is 0x%02x, expected 0x%02x\n", i,
			       data[i], want);
	}
	printf("cluster %ld: %d old bytes, %d other wrong bytes\n", cs, bad,
	       wrong);
	return bad || wrong ? 1 : 0;
}
