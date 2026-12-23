// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * A buffered write into allocated clusters past the initialized size, whose
 * copy stops inside a block, must not lose what it has already copied.
 *
 * The source starts SHIFT bytes before a page that a second thread answers
 * through userfaultfd and drops again with MADV_DONTNEED. The write finds the
 * page when it faults its source in, and sometimes not when it copies: then it
 * goes on with the SHIFT bytes alone and waits for the page. While it waits,
 * this program writes the folio back and drops it from the page cache. The
 * rest of the write must read the block back from disk, not zero it.
 *
 * Usage: vdl_short_copy FILE ROUNDS
 * FILE exists with at least ROUNDS + 1 pages below its size, all past its
 * initialized size, which has to be 0. Prints how many rounds met a short
 * copy. Exit status 0 when no byte was lost, 1 when one was, 2 on a setup
 * error, 3 when no round met a short copy. Needs root.
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <linux/userfaultfd.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>

#define DATA	0x22
#define SHIFT	100

static long pg;
static int fd, uffd;
static unsigned char *buf, *fill;
static off_t pos;
static atomic_int done;

static void die(const char *what)
{
	perror(what);
	exit(2);
}

static void *writer(void *arg)
{
	if (pwrite(fd, buf + pg - SHIFT, pg, pos) != pg)
		die("pwrite");
	atomic_store(&done, 1);
	return arg;
}

static int in_cache(void)
{
	unsigned char vec = 0;
	void *m = mmap(NULL, pg, PROT_READ, MAP_SHARED, fd, pos);

	if (m == MAP_FAILED || mincore(m, pg, &vec))
		die("mincore");
	munmap(m, pg);
	return vec & 1;
}

static int short_copy(void)
{
	unsigned char *m = mmap(NULL, pg, PROT_READ, MAP_SHARED, fd, pos);
	int hit;

	if (m == MAP_FAILED)
		die("mmap file");
	hit = m[0] == DATA && m[SHIFT] != DATA;
	munmap(m, pg);
	return hit;
}

static void answer(void)
{
	struct uffdio_copy copy = {
		.dst = (unsigned long)buf + pg,
		.src = (unsigned long)fill,
		.len = pg,
	};

	if (ioctl(uffd, UFFDIO_COPY, &copy))
		die("UFFDIO_COPY");
}

int main(int argc, char **argv)
{
	struct uffdio_api api = { .api = UFFD_API };
	struct uffdio_register reg = { .mode = UFFDIO_REGISTER_MODE_MISSING };
	struct pollfd pfd = { .events = POLLIN };
	int rounds, r, i, hits = 0, stuck = 0, lost = 0;
	unsigned char *got;
	struct uffd_msg msg;
	pthread_t t;

	if (argc != 3)
		return 2;
	pg = sysconf(_SC_PAGESIZE);
	rounds = atoi(argv[2]);
	fd = open(argv[1], O_RDWR);
	if (fd < 0)
		die("open");
	buf = mmap(NULL, 2 * pg, PROT_READ | PROT_WRITE,
		   MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	fill = mmap(NULL, pg, PROT_READ | PROT_WRITE,
		    MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	got = malloc(pg);
	if (buf == MAP_FAILED || fill == MAP_FAILED || !got)
		die("mmap source");
	memset(buf, DATA, pg);
	memset(fill, DATA, pg);
	uffd = syscall(SYS_userfaultfd, O_CLOEXEC | O_NONBLOCK);
	if (uffd < 0 || ioctl(uffd, UFFDIO_API, &api))
		die("userfaultfd");
	reg.range.start = (unsigned long)buf + pg;
	reg.range.len = pg;
	if (ioctl(uffd, UFFDIO_REGISTER, &reg))
		die("UFFDIO_REGISTER");
	pfd.fd = uffd;

	for (r = 0; r < rounds; r++) {
		int hit = 0;

		/* page aligned, so past what earlier rounds have written */
		pos = (off_t)(r + 1) * pg;
		atomic_store(&done, 0);
		if (madvise(buf + pg, pg, MADV_DONTNEED))
			die("madvise");
		if (pthread_create(&t, NULL, writer, NULL))
			die("pthread_create");
		while (!atomic_load(&done)) {
			if (poll(&pfd, 1, 1) != 1 ||
			    read(uffd, &msg, sizeof(msg)) != sizeof(msg))
				continue;
			if (!hit && short_copy()) {
				hit = 1;
				if (sync_file_range(fd, pos, pg, 7))
					die("sync_file_range");
				for (i = 0; i < 50 && in_cache(); i++) {
					posix_fadvise(fd, pos, pg, POSIX_FADV_DONTNEED);
					usleep(1000);
				}
				stuck += in_cache();
			}
			answer();
			if (!hit) {
				/* let the writer get past its fault, then drop */
				for (i = 0; i < (r * 7) % 400; i++)
					atomic_load(&done);
				madvise(buf + pg, pg, MADV_DONTNEED);
			}
		}
		pthread_join(t, NULL);
		hits += hit;
		if (pread(fd, got, pg, pos) != pg)
			die("pread");
		for (i = 0; i < pg; i++)
			if (got[i] != DATA)
				break;
		if (i < pg) {
			if (!lost++)
				printf("round %d: byte %d is 0x%02x\n", r, i, got[i]);
		}
	}
	printf("%d of %d rounds met a short copy, %d folios stayed in the page cache, %d rounds lost data\n",
	       hits, rounds, stuck, lost);
	return lost ? 1 : hits ? 0 : 3;
}
