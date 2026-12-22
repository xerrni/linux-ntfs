// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * Race a size extension against stores through a shared mapping of the page
 * that holds the old end of file (see eof_folio_race.sh).
 *
 *   eof_folio_race DIR OP MODE LAYOUT SECONDS
 *
 * Each round makes a file of OLD bytes of 0x5a and maps its first page
 * twice, shared and writable (A and B). It stores 0xee at JUNK through A,
 * past the end of file, and reads B so that B has a read-only PTE. Then it
 * extends the file by OP while a second thread, pinned to another CPU,
 * waits until fstat() shows the new size and stores 'S' at GAP, which is
 * now inside the file:
 *   write     pwrite() of 16 bytes at WPOS
 *   truncate  ftruncate() to WPOS + 16
 *   falloc    fallocate() mode 0 of [WPOS, WPOS + 16)
 *   stream    the NTFS_IOC_STREAM_WRITE ioctl writes 16 bytes at WPOS of
 *             the named stream "s", and the file mapped and checked is
 *             DIR/race:s (needs the mount option streams_interface=windows)
 *   direct    an O_DIRECT pwrite() of 1024 bytes at the old end of file, for
 *             which LAYOUT is ignored: OLD 1024, JUNK 1500, GAP 100. JUNK is
 *             in the range of the write and must be 'W' afterwards, also when
 *             the page is read from disk again. A private mapping of the page
 *             has a change below and one past the old end of file, and must
 *             keep both.
 * MODE says which mapping the second store goes through:
 *   twomap    B: the store faults into ->page_mkwrite()
 *   onemap    A: its PTE is writable unless the kernel write-protected it
 * LAYOUT places the old end of file, JUNK, GAP and the extension:
 *   mid       OLD 1000, JUNK 2000, GAP 1500, WPOS 3072
 *   sector    OLD 1000, JUNK 1004, GAP 1006, WPOS 1008: the extension ends
 *             inside the 512-byte block that holds the old end of file
 *   pageedge  OLD 3700, JUNK 3900, GAP 3800, WPOS 4000: that block is the
 *             last one of its page
 * After the extension the round reads JUNK and GAP with pread(). JUNK must
 * be 0 (else "stale": a byte stored past the end of file became file data)
 * and GAP must be 'S' (else "lost": a store made after the new size was
 * visible was zeroed). Rounds run for SECONDS. Prints one PASS or FAIL line
 * with the counts; exit status 1 on any stale or lost round, 2 on a setup
 * error.
 *
 * Example: eof_folio_race /mnt/test write onemap mid 2
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <linux/ioctl.h>
#include <linux/types.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

/* From include/uapi/linux/ntfs.h, which older build hosts do not have. */
struct ntfs_stream {
	__aligned_u64 stream_offset;
	__aligned_u64 io_len;
	__aligned_u64 bytes_returned;
	__u32 name_len;
	__u32 flags;
	__aligned_u64 reserved;
	__u8 buffer[];
};
#define NTFS_IOC_STREAM_WRITE _IOWR(0xEF, 2, struct ntfs_stream)

#define WLEN 16
static int OLD = 1000, JUNK = 2000, GAP = 1500, WPOS = 3072;

static char dbuf[1024] __attribute__((aligned(4096)));
static int fd;
static char *store_map;
static atomic_int round_go, ready, done;

static void pin(int cpu)
{
	cpu_set_t set;

	CPU_ZERO(&set);
	CPU_SET(cpu % sysconf(_SC_NPROCESSORS_ONLN), &set);
	sched_setaffinity(0, sizeof(set), &set);
}

/*
 * One thread for the whole run, released by a counter: a thread created per
 * round starts after the extension is over.
 */
static void *storer(void *arg)
{
	struct stat st;
	int seen = 0;

	(void)arg;
	pin(1);
	for (;;) {
		while (atomic_load(&round_go) == seen)
			;
		seen = atomic_load(&round_go);
		if (seen < 0)
			return NULL;
		atomic_store(&ready, seen);
		do {
			fstat(fd, &st);
		} while (st.st_size <= OLD);
		store_map[GAP] = 'S';
		atomic_store(&done, seen);
	}
}

static int extend(const char *op, int bfd, struct ntfs_stream *req)
{
	char buf[WLEN];

	memset(buf, 'W', WLEN);
	if (!strcmp(op, "truncate"))
		return ftruncate(fd, WPOS + WLEN);
	if (!strcmp(op, "falloc"))
		return fallocate(fd, 0, WPOS, WLEN);
	if (!strcmp(op, "direct"))
		return pwrite(bfd, dbuf, 1024, WPOS) == 1024 ? 0 : -1;
	if (!strcmp(op, "stream"))
		return ioctl(bfd, NTFS_IOC_STREAM_WRITE, req) ||
		       req->bytes_returned != WLEN ? -1 : 0;
	return pwrite(fd, buf, WLEN, WPOS) == WLEN ? 0 : -1;
}

int main(int argc, char **argv)
{
	char path[4096], spath[4096], old[4096], c, j;
	int rounds = 0, stale = 0, lost = 0, twomap, stream, direct, bfd = -1;
	const char *op, *layout;
	struct ntfs_stream *req;
	pthread_t t;
	time_t stop;

	if (argc != 6) {
		fprintf(stderr, "usage: %s DIR OP MODE LAYOUT SECONDS\n", argv[0]);
		return 2;
	}
	op = argv[2];
	twomap = !strcmp(argv[3], "twomap");
	layout = argv[4];
	stream = !strcmp(op, "stream");
	direct = !strcmp(op, "direct");
	memset(dbuf, 'W', sizeof(dbuf));
	if (direct) {
		OLD = 1024; JUNK = 1500; GAP = 100; WPOS = 1024;
	} else if (!strcmp(layout, "sector")) {
		JUNK = 1004; GAP = 1006; WPOS = 1008;
	} else if (!strcmp(layout, "pageedge")) {
		OLD = 3700; JUNK = 3900; GAP = 3800; WPOS = 4000;
	} else if (strcmp(layout, "mid")) {
		fprintf(stderr, "unknown layout %s\n", layout);
		return 2;
	}
	req = calloc(1, sizeof(*req) + 1 + WLEN);
	if (!req)
		return 2;
	req->stream_offset = WPOS;
	req->io_len = WLEN;
	req->name_len = 1;
	req->buffer[0] = 's';
	memset(req->buffer + 1, 'W', WLEN);
	memset(old, 0x5a, OLD);
	snprintf(path, sizeof(path), "%s/race", argv[1]);
	snprintf(spath, sizeof(spath), "%s/race:s", argv[1]);
	stop = time(NULL) + atoi(argv[5]);
	pin(0);
	pthread_create(&t, NULL, storer, NULL);
	while (time(NULL) < stop) {
		char *a, *b, *priv = NULL;

		unlink(path);
		if (stream) {
			bfd = open(path, O_RDWR | O_CREAT, 0644);
			if (bfd < 0)
				return perror("open base"), 2;
		}
		fd = open(stream ? spath : path, O_RDWR | O_CREAT, 0644);
		if (fd < 0 || pwrite(fd, old, OLD, 0) != OLD)
			return perror("setup"), 2;
		if (direct) {
			fsync(fd);
			bfd = open(path, O_WRONLY | O_DIRECT);
			if (bfd < 0)
				return perror("open direct"), 2;
		}
		a = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
		b = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
		if (a == MAP_FAILED || b == MAP_FAILED)
			return perror("mmap"), 2;
		a[JUNK] = (char)0xee;
		(void)*(volatile char *)b;
		if (direct) {
			priv = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
			if (priv == MAP_FAILED)
				return perror("mmap private"), 2;
			priv[200] = 'P';
			priv[JUNK] = 'P';
		}
		store_map = twomap ? b : a;
		atomic_store(&round_go, rounds + 1);
		while (atomic_load(&ready) != rounds + 1)
			;
		if (extend(op, bfd, req))
			return perror(op), 2;
		while (atomic_load(&done) != rounds + 1)
			;
		munmap(a, 4096);
		munmap(b, 4096);
		rounds++;
		if (pread(fd, &c, 1, GAP) != 1 || pread(fd, &j, 1, JUNK) != 1)
			return perror("pread"), 2;
		stale += j != (direct ? 'W' : 0);
		lost += c != 'S';
		if (direct) {
			fsync(fd);
			posix_fadvise(fd, 0, 0, POSIX_FADV_DONTNEED);
			if (pread(fd, &c, 1, GAP) != 1 || pread(fd, &j, 1, JUNK) != 1)
				return perror("pread again"), 2;
			stale += j != 'W';
			lost += c != 'S' || priv[200] != 'P' || priv[JUNK] != 'P';
			munmap(priv, 4096);
		}
		close(fd);
		if (bfd >= 0)
			close(bfd);
		bfd = -1;
	}
	atomic_store(&round_go, -1);
	pthread_join(t, NULL);
	printf("%s: eof folio race %s %s %s: stale %d, lost %d, of %d rounds\n",
	       stale || lost ? "FAIL" : "PASS", op, argv[3], layout, stale, lost,
	       rounds);
	return stale || lost ? 1 : 0;
}
