// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * A write past the end of a file zeroes the gap from the old end first. When
 * writeback allocates the delalloc cluster that has the old end meanwhile and
 * the page is dropped, the zeroing must notice that its mapping is stale. Else
 * it zeroes the whole block around the old end, also the bytes before it.
 *
 * The parent writes a file of SIZE bytes (not aligned to a block), and appends
 * at GAP, again and again, while two children write the page of the old end back
 * and drop it. A low vm.dirty_bytes lets the append sleep between its mapping
 * and the page.
 *
 * Usage: zero_gap_race FILE SECONDS
 * Exit status 0 when all bytes before the old end stay, 1 when some do not.
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define SIZE	5000
#define GAP	20000

int main(int argc, char **argv)
{
	unsigned char data[SIZE], got[SIZE];
	unsigned long n = 0, bad = 0;
	time_t end;
	int fd, i;

	if (argc != 3)
		return 2;
	memset(data, 0x33, sizeof(data));
	fd = open(argv[1], O_RDWR | O_CREAT | O_TRUNC, 0644);
	if (fd < 0) {
		perror("open");
		return 2;
	}
	for (i = 0; i < 2; i++) {
		if (fork())
			continue;
		prctl(PR_SET_PDEATHSIG, SIGKILL);
		for (;;) {
			sync_file_range(fd, 4096, 4096, SYNC_FILE_RANGE_WAIT_BEFORE |
					SYNC_FILE_RANGE_WRITE | SYNC_FILE_RANGE_WAIT_AFTER);
			posix_fadvise(fd, 4096, 4096, POSIX_FADV_DONTNEED);
		}
	}
	for (end = time(NULL) + atoi(argv[2]); time(NULL) < end; n++) {
		if (ftruncate(fd, 0) || pwrite(fd, data, SIZE, 0) != SIZE ||
		    pwrite(fd, data, 100, GAP) != 100 || pread(fd, got, SIZE, 0) != SIZE) {
			perror("write");
			return 2;
		}
		for (i = 0; i < SIZE && got[i] == data[i]; i++)
			;
		if (i < SIZE && !bad++)
			printf("round %lu: byte %d is 0x%02x\n", n, i, got[i]);
	}
	printf("%lu rounds, %lu lost data\n", n, bad);
	return bad ? 1 : 0;
}
