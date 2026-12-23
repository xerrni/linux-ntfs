// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * A file whose initialized size is below its size, with its clusters
 * allocated, as Windows leaves files. A buffered write into such a cluster,
 * below the size but past the initialized size, blocks on a userfaultfd page
 * before it copies anything. Meanwhile the test drops the cluster from the
 * page cache and reads it through a shared mapping (a page fault does not
 * wait for the writer's inode lock). The writer has not written the cluster
 * yet, so the read must show zeroes, never what the cluster holds on disk
 * (the MARK pattern the script wrote before it lowered the initialized size).
 *
 * With AHEAD, the write starts AHEAD clusters earlier and blocks only at the
 * one at OFFSET. What it has written by then must read back, also after it
 * was written back and dropped from the page cache, during the write and after.
 *
 * With TAIL, the write is a direct one and goes on for TAIL bytes after the
 * cluster at OFFSET. A hole in FILE before OFFSET makes it go on through the
 * page cache, where it blocks.
 *
 * Usage: vdl_write_stale FILE OFFSET CLUSTER_SIZE [AHEAD [TAIL]]
 * FILE exists, its initialized size is 0. OFFSET must be page and cluster
 * aligned. Exit status 0 when nothing of the old data shows and the file
 * reads back right, 1 when it shows or the data is wrong, 2 on a setup
 * error. Needs root (userfaultfd for kernel-mode faults, drop_caches).
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <linux/userfaultfd.h>
#include <poll.h>
#include <sched.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

#define MARK	0xab	/* what the clusters hold past the initialized size */
#define DATA	0x22	/* the write that blocks */
#define BLOCK	512

struct child_args {
	int fd;
	const void *src;
	size_t len;
	off_t pos;
};

/* shares the mm with the parent (CLONE_VM), so the userfaultfd range applies */
static int writer(void *arg)
{
	struct child_args *a = arg;

	return pwrite(a->fd, a->src, a->len, a->pos) != (ssize_t)a->len;
}

static void die(const char *what)
{
	perror(what);
	exit(2);
}

static int resident(int fd, off_t off, size_t len, long pg)
{
	unsigned char vec[64] = { 0 };
	size_t i, n = (len + pg - 1) / pg;
	void *m = mmap(NULL, len, PROT_READ, MAP_SHARED, fd, off);
	int any = 0;

	if (m == MAP_FAILED)
		die("mmap for mincore");
	if (n > sizeof(vec) || mincore(m, len, vec))
		die("mincore");
	munmap(m, len);
	for (i = 0; i < n; i++)
		any |= vec[i] & 1;
	return any;
}

static size_t check(int fd, off_t pos, size_t cs, const char *when)
{
	unsigned char *d = malloc(cs);
	size_t i, bad = 0;

	if (!d || pread(fd, d, cs, pos) != (ssize_t)cs)
		die("pread");
	for (i = 0; i < cs; i++)
		if (d[i] != DATA && !bad++)
			printf("%s: byte %zu is 0x%02x, expected 0x%02x\n",
			       when, i, d[i], DATA);
	if (bad)
		printf("%s: %zu bytes wrong\n", when, bad);
	free(d);
	return bad;
}

int main(int argc, char **argv)
{
	long pg = sysconf(_SC_PAGESIZE);
	struct uffdio_api api = { .api = UFFD_API };
	struct uffdio_register reg;
	struct uffdio_copy copy;
	struct uffd_msg msg;
	struct pollfd pfd;
	unsigned char *buf, *fill, *file;
	size_t cs, len, i, ahead, tail, stale = 0, lost = 0, bad;
	off_t pos;
	int fd, wfd, uffd, status, dc, tries;
	pid_t pid;

	if (argc < 4 || argc > 6)
		return 2;
	pos = atoll(argv[2]);
	cs = atoll(argv[3]);
	len = (cs + pg - 1) / pg * pg;	/* the source and the mapping */
	ahead = argc >= 5 ? atoll(argv[4]) * len : 0;
	tail = argc == 6 ? atoll(argv[5]) : 0;
	len = (cs + tail + pg - 1) / pg * pg;
	fd = open(argv[1], O_RDWR);
	wfd = open(argv[1], O_RDWR | (tail ? O_DIRECT : 0));
	if (fd < 0 || wfd < 0)
		die("open");

	/* the source of the second write faults through userfaultfd */
	buf = mmap(NULL, ahead + len, PROT_READ | PROT_WRITE,
		   MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	fill = mmap(NULL, ahead + len, PROT_READ | PROT_WRITE,
		    MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if (buf == MAP_FAILED || fill == MAP_FAILED)
		die("mmap source");
	memset(fill, DATA, ahead + len);
	uffd = syscall(SYS_userfaultfd, O_CLOEXEC | O_NONBLOCK);
	if (uffd < 0)
		die("userfaultfd");
	if (ioctl(uffd, UFFDIO_API, &api))
		die("UFFDIO_API");
	reg.range.start = (unsigned long)buf;
	reg.range.len = ahead + len;
	reg.mode = UFFDIO_REGISTER_MODE_MISSING;
	if (ioctl(uffd, UFFDIO_REGISTER, &reg))
		die("UFFDIO_REGISTER");
	copy.dst = (unsigned long)buf;
	copy.src = (unsigned long)fill;
	copy.len = ahead;
	copy.mode = 0;
	if (ahead && ioctl(uffd, UFFDIO_COPY, &copy))
		die("UFFDIO_COPY");

	struct child_args args = { wfd, buf, ahead + cs + tail, pos - ahead };
	size_t stack_size = 1 << 20;
	char *stack = mmap(NULL, stack_size, PROT_READ | PROT_WRITE,
			   MAP_PRIVATE | MAP_ANONYMOUS | MAP_STACK, -1, 0);

	if (stack == MAP_FAILED)
		die("stack");
	pid = clone(writer, stack + stack_size, CLONE_VM | SIGCHLD, &args);
	if (pid < 0)
		die("clone");
	pfd.fd = uffd;
	pfd.events = POLLIN;
	if (poll(&pfd, 1, 10000) != 1 || read(uffd, &msg, sizeof(msg)) != sizeof(msg))
		die("waiting for the fault");

	len = (cs + pg - 1) / pg * pg;
	/*
	 * The writer holds the inode lock and blocks before its copy. Drop
	 * the cluster from the page cache, unless the write left it dirty.
	 */
	if (sync_file_range(fd, 0, 0, SYNC_FILE_RANGE_WAIT_BEFORE |
			    SYNC_FILE_RANGE_WRITE | SYNC_FILE_RANGE_WAIT_AFTER))
		die("sync_file_range");
	for (tries = 0; tries < 10 && resident(fd, pos, len, pg); tries++) {
		posix_fadvise(fd, pos, len, POSIX_FADV_DONTNEED);
		usleep(100000);
	}
	printf("cluster %s the page cache while the write was blocked\n",
	       resident(fd, pos, len, pg) ? "stayed in" : "dropped from");
	file = mmap(NULL, len, PROT_READ, MAP_SHARED, fd, pos);
	if (file == MAP_FAILED)
		die("mmap file");
	for (i = 0; i < cs; i++)
		stale += file[i] == MARK;
	if (stale)
		printf("while the write was blocked: %zu of %zu bytes read 0x%02x (old data)\n",
		       stale, cs, MARK);
	munmap(file, len);
	if (ahead) {
		posix_fadvise(fd, pos - ahead, ahead, POSIX_FADV_DONTNEED);
		printf("the written part %s the page cache\n",
		       resident(fd, pos - ahead, pg, pg) ? "stayed in" : "dropped from");
		file = mmap(NULL, ahead, PROT_READ, MAP_SHARED, fd, pos - ahead);
		if (file == MAP_FAILED)
			die("mmap the written part");
		for (i = 0; i < ahead; i++)
			lost += file[i] != DATA;
		if (lost)
			printf("while the write was blocked: %zu of %zu written bytes do not read back\n",
			       lost, ahead);
		munmap(file, ahead);
	}

	len = (cs + tail + pg - 1) / pg * pg;
	copy.dst = (unsigned long)buf + ahead;
	copy.src = (unsigned long)fill + ahead;
	copy.len = len;
	copy.mode = 0;
	if (ioctl(uffd, UFFDIO_COPY, &copy))
		die("UFFDIO_COPY");
	if (waitpid(pid, &status, 0) != pid || !WIFEXITED(status) ||
	    WEXITSTATUS(status)) {
		fprintf(stderr, "the write failed or was short\n");
		return 2;
	}

	bad = check(fd, pos - ahead, ahead + cs + tail, "page cache");
	if (fsync(fd))
		die("fsync");
	dc = open("/proc/sys/vm/drop_caches", O_WRONLY);
	if (dc < 0 || write(dc, "3\n", 2) != 2)
		die("drop_caches");
	close(dc);
	bad += check(fd, pos - ahead, ahead + cs + tail, "disk");
	return stale || lost || bad ? 1 : 0;
}
