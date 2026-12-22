// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * A buffered write that starts at or below the initialized size and ends
 * past it raises initialized_size before it copies its data. Here the
 * cluster at OFFSET is delalloc and only its first 512-byte block is dirty
 * (an earlier write of 512 bytes), and a second write of one cluster at
 * OFFSET blocks on a userfaultfd page before it copies anything. Meanwhile
 * the test writes the file back with sync_file_range(), which allocates the
 * cluster and writes its one dirty block, drops the page from the page
 * cache, and reads the cluster through a shared mapping (a page fault does
 * not wait for the writer's inode lock). The rest of the cluster is below
 * the new initialized size, so the read comes from the disk: it must not
 * show what the clusters held before (the MARK pattern the script fills the
 * free space with).
 *
 * With SYNCED, the first write has that many bytes and is synced, so that the
 * cluster is allocated with old data past them, and the second write appends
 * the rest of the cluster.
 *
 * With BEFORE (a multiple of the page size), the second write starts that many
 * bytes before OFFSET, in a hole. It gets a mapping for the hole first, and
 * the cluster at OFFSET is a later part of the same write.
 *
 * With DIRECT, the file is extended over the cluster first, and the second write
 * is an O_DIRECT one. It meets the hole and goes on through the page cache.
 *
 * Usage: init_extend_stale FILE OFFSET CLUSTER_SIZE [SYNCED [BEFORE [DIRECT]]]
 * OFFSET must be page and cluster aligned. Exit status 0 when nothing of
 * the old data shows and the file reads back right, 1 when it shows or the
 * data is wrong, 2 on a setup error. Needs root (userfaultfd for
 * kernel-mode faults, drop_caches).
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

#define MARK	0xee	/* what the free space held */
#define FIRST	0x11	/* the earlier write of one block */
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
	unsigned char *buf, *fill, *file, first[BLOCK];
	size_t cs, len, i, start, synced, before, srclen, stale = 0, bad;
	off_t pos;
	int fd, wfd, uffd, status, dc, tries, direct;
	pid_t pid;

	if (argc < 4 || argc > 7)
		return 2;
	synced = argc > 4 ? atoll(argv[4]) : 0;
	before = argc > 5 ? atoll(argv[5]) : 0;
	direct = argc > 6 && atoi(argv[6]);
	start = synced ? synced : BLOCK;	/* old data can follow here */
	pos = atoll(argv[2]);
	cs = atoll(argv[3]);
	len = (cs + pg - 1) / pg * pg;	/* the mapping */
	srclen = before + len;
	fd = open(argv[1], O_RDWR | O_CREAT | O_TRUNC, 0644);
	if (fd < 0)
		die("open");

	/* the earlier write: the cluster is delalloc, one block of it dirty */
	memset(first, synced ? DATA : FIRST, sizeof(first));
	for (i = 0; i < start; i += sizeof(first))
		if (pwrite(fd, first, sizeof(first), pos + i) != sizeof(first))
			die("first pwrite");
	if (synced && fsync(fd))
		die("fsync the first write");
	wfd = fd;
	if (direct) {
		if (ftruncate(fd, pos + cs) || fsync(fd))
			die("extend");
		wfd = open(argv[1], O_WRONLY | O_DIRECT);
		if (wfd < 0)
			die("open O_DIRECT");
	}

	/* the source of the second write faults through userfaultfd */
	buf = mmap(NULL, srclen, PROT_READ | PROT_WRITE,
		   MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	fill = mmap(NULL, srclen, PROT_READ | PROT_WRITE,
		    MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if (buf == MAP_FAILED || fill == MAP_FAILED)
		die("mmap source");
	memset(fill, DATA, srclen);
	uffd = syscall(SYS_userfaultfd, O_CLOEXEC | O_NONBLOCK);
	if (uffd < 0)
		die("userfaultfd");
	if (ioctl(uffd, UFFDIO_API, &api))
		die("UFFDIO_API");
	reg.range.start = (unsigned long)buf;
	reg.range.len = srclen;
	reg.mode = UFFDIO_REGISTER_MODE_MISSING;
	if (ioctl(uffd, UFFDIO_REGISTER, &reg))
		die("UFFDIO_REGISTER");

	struct child_args args = { wfd, buf, before + cs - synced,
				     pos + synced - before };

	if (direct) {
		args.len = before + cs;
		args.pos = pos - before;
	}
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

	/* The writer holds the inode lock and has raised initialized_size. */
	if (sync_file_range(fd, pos, synced ? cs : BLOCK, SYNC_FILE_RANGE_WAIT_BEFORE |
			    SYNC_FILE_RANGE_WRITE | SYNC_FILE_RANGE_WAIT_AFTER))
		die("sync_file_range");
	for (tries = 0; tries < 10 && resident(fd, pos, len, pg); tries++) {
		posix_fadvise(fd, pos, len, POSIX_FADV_DONTNEED);
		usleep(100000);
	}
	if (resident(fd, pos, len, pg)) {
		fprintf(stderr, "the cluster stays in the page cache\n");
		return 2;
	}
	file = mmap(NULL, len, PROT_READ, MAP_SHARED, fd, pos);
	if (file == MAP_FAILED)
		die("mmap file");
	for (i = start; i < cs; i++)
		stale += file[i] == MARK;
	if (stale)
		printf("while the write was blocked: %zu of the %zu bytes after the first write read 0x%02x (old data)\n",
		       stale, cs - start, MARK);
	munmap(file, len);

	copy.dst = (unsigned long)buf;
	copy.src = (unsigned long)fill;
	copy.len = srclen;
	copy.mode = 0;
	if (ioctl(uffd, UFFDIO_COPY, &copy))
		die("UFFDIO_COPY");
	if (waitpid(pid, &status, 0) != pid || !WIFEXITED(status) ||
	    WEXITSTATUS(status)) {
		fprintf(stderr, "the write failed or was short\n");
		return 2;
	}

	bad = check(fd, pos, cs, "page cache");
	if (fsync(fd))
		die("fsync");
	dc = open("/proc/sys/vm/drop_caches", O_WRONLY);
	if (dc < 0 || write(dc, "3\n", 2) != 2)
		die("drop_caches");
	close(dc);
	bad += check(fd, pos, cs, "disk");
	return stale || bad ? 1 : 0;
}
