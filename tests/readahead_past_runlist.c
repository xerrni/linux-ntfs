// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * readahead_past_runlist FILE MODE SECONDS
 *
 * Races readahead(2) of the first 8 MiB of FILE with a shrink of FILE.
 * do_page_cache_ra() reads i_size before it takes the invalidate lock, so
 * a readahead that started before the shrink can map offsets past the new
 * end of the runlist.  ntfs_read_iomap_begin_non_resident() then computed
 * a negative length ("WARNING in iomap_iter", found by syzbot ci).
 *
 * MODE truncate: ftruncate() to 8 MiB and back to 64 KiB.
 * MODE shortwrite: a buffered pwrite() of 8 MiB at 64 KiB whose source has
 * only 256 KiB readable, again and again; only the short write's rollback
 * shrinks the file (since "ntfs: trim the sizes after a short write").
 *
 * Prints the number of rounds.  The guest script looks for the warning.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define BIG (8L << 20)
#define SMALL (64L << 10)
#define READABLE (256L << 10)

static int fd;
static volatile int stop;

static void *reader(void *arg)
{
	(void)arg;
	while (!stop) {
		readahead(fd, 0, BIG);
		posix_fadvise(fd, 0, BIG, POSIX_FADV_DONTNEED);
	}
	return NULL;
}

int main(int argc, char **argv)
{
	pthread_t t[2];
	char *buf;
	long rounds = 0;
	time_t end;
	int shortwrite, i;

	if (argc != 4) {
		fprintf(stderr, "usage: %s FILE truncate|shortwrite SECONDS\n",
			argv[0]);
		return 2;
	}
	shortwrite = !strcmp(argv[2], "shortwrite");
	end = time(NULL) + atoi(argv[3]);
	fd = open(argv[1], O_RDWR | O_CREAT | O_TRUNC, 0644);
	if (fd < 0) {
		perror("open");
		return 2;
	}
	/* non-resident from the start */
	buf = mmap(NULL, BIG, PROT_READ | PROT_WRITE,
		   MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if (buf == MAP_FAILED) {
		perror("mmap");
		return 2;
	}
	memset(buf, 0x5a, BIG);
	if (pwrite(fd, buf, SMALL, 0) != SMALL) {
		perror("pwrite");
		return 2;
	}
	/* the source of the short write: READABLE bytes, then nothing */
	if (mprotect(buf + READABLE, BIG - READABLE, PROT_NONE)) {
		perror("mprotect");
		return 2;
	}
	for (i = 0; i < 2; i++)
		pthread_create(&t[i], NULL, reader, NULL);
	while (time(NULL) < end) {
		if (shortwrite) {
			/* its rollback shrinks the file; short or EFAULT */
			if (pwrite(fd, buf, BIG - SMALL, SMALL) < 0 &&
			    errno != EFAULT)
				perror("pwrite short");
		} else {
			if (ftruncate(fd, BIG))
				perror("ftruncate up");
			if (ftruncate(fd, SMALL))
				perror("ftruncate down");
		}
		rounds++;
	}
	stop = 1;
	for (i = 0; i < 2; i++)
		pthread_join(t[i], NULL);
	printf("%s: %ld rounds\n", argv[2], rounds);
	return 0;
}
