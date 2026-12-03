# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): killed_short_write.sh, but
# while the killed writer's copy is blocked, sync_file_range() writes back
# the first page of the write. Writeback then allocates the write's clusters
# on disk, so the rest of the cluster the copy stopped in, and the clusters
# after it, must still read as zeroes after the kill.
KILLED_ARG=sync
. "$HARNESS/killed_short_write.sh"
