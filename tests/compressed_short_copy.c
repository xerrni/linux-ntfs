// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * Overwrite a compression block with a write whose source loses its second
 * half between the kernel's check of the source and the copy.
 *
 * Usage: compressed_short_copy FILE BLOCK_SIZE SECONDS DEVICE
 *
 * FILE holds one block of 'O'.  One thread makes the second half of the source
 * unreadable at a moment that moves through the write call, round by round.
 * When the copy stops early, the write returns a short count or an error.  The
 * part of the block that it did not reach must still be 'O'.  Pages of the
 * block are dropped from the cache first, so that the kernel gets new ones.
 * Those of DEVICE, which holds the file system, are dropped too: compressed
 * reads may find old data there (tests/ntfs_compressed_reread.sh).
 *
 * Prints the number of rounds, of short writes and of rounds with wrong data.
 * Exits with 1 if there were any of the last kind, 2 on an error.
 */
#define _GNU_SOURCE
#include <err.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

static size_t size;
static char *src;
static atomic_long go, done;
static long delay;

static void *cutter(void *arg)
{
	long seen = 0;

	for (;;) {
		long r;

		while ((r = atomic_load(&go)) == seen)
			;
		seen = r;
		if (r < 0)
			return arg;
		for (volatile long i = 0; i < delay; i++)
			;
		if (mprotect(src + size / 2, size / 2, PROT_NONE))
			err(2, "mprotect");
		atomic_store(&done, r);
	}
}

static void drop(int fd, int dev)
{
	if (posix_fadvise(fd, 0, 0, POSIX_FADV_DONTNEED) ||
	    posix_fadvise(dev, 0, 0, POSIX_FADV_DONTNEED))
		errx(2, "fadvise");
}

static double now(void)
{
	struct timespec t;

	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec + t.tv_nsec / 1e9;
}

int main(int argc, char **argv)
{
	long rounds = 0, shorts = 0, failed = 0, bad = 0, max_delay = 1000;
	char *old, *got;
	unsigned int seed = 1;
	pthread_t t;
	double end;
	int fd, dev;

	if (argc != 5)
		errx(2, "usage: compressed_short_copy FILE BLOCK_SIZE SECONDS DEVICE");
	size = strtoul(argv[2], NULL, 0);
	fd = open(argv[1], O_RDWR);
	if (fd < 0)
		err(2, "%s", argv[1]);
	dev = open(argv[4], O_RDONLY);
	if (dev < 0)
		err(2, "%s", argv[4]);
	src = mmap(NULL, size, PROT_READ | PROT_WRITE,
		   MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	old = malloc(size);
	got = malloc(size);
	if (src == MAP_FAILED || !old || !got)
		err(2, "memory");
	memset(old, 'O', size);
	/* Data that does not compress is written as it is. */
	for (size_t i = 0; i < size; i++)
		src[i] = 'a' + rand_r(&seed) % 26;
	if (pthread_create(&t, NULL, cutter, NULL))
		errx(2, "pthread_create");

	end = now() + atof(argv[3]);
	while (now() < end) {
		ssize_t n, r;

		rounds++;
		if (pwrite(fd, old, size, 0) != (ssize_t)size || fsync(fd))
			err(2, "restore");
		drop(fd, dev);
		delay = rand_r(&seed) % max_delay;
		atomic_store(&go, rounds);
		n = pwrite(fd, src, size, 0);
		while (atomic_load(&done) != rounds)
			;
		if (mprotect(src + size / 2, size / 2, PROT_READ | PROT_WRITE))
			err(2, "mprotect");
		if (n == (ssize_t)size) {
			/* The cut came too late: look earlier. */
			if (max_delay > 200)
				max_delay -= max_delay / 100;
			continue;
		}
		if (max_delay < 1000000)
			max_delay += max_delay / 50 + 1;
		if (n < 0) {
			if (errno != EFAULT)
				err(2, "write");
			failed++;
			n = 0;
		} else {
			shorts++;
		}
		for (int disk = 0; disk < 2; disk++) {
			r = pread(fd, got, size, 0);
			if (r != (ssize_t)size)
				err(2, "read");
			/*
			 * An error says nothing about the first half: it may
			 * have been written.
			 */
			if (memcmp(got + (n ? n : (ssize_t)size / 2), old,
				   size - (n ? n : (ssize_t)size / 2))) {
				bad++;
				break;
			}
			drop(fd, dev);
		}
	}
	atomic_store(&go, -1);
	pthread_join(t, NULL);
	printf("%ld rounds, %ld short, %ld failed, %ld with wrong data\n",
	       rounds, shorts, failed, bad);
	return bad ? 1 : 0;
}
