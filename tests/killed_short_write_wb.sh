# SPDX-License-Identifier: GPL-2.0-or-later
# Guest script (run with run_guest_script.sh): killed_short_write.sh, but
# while the killed writer's copy is blocked, sync_file_range() writes back
# the first page of the write. Writeback then allocates the write's clusters
# on disk, so the rest of the cluster the copy stopped in, and the clusters
# after it, must still read as zeroes after the kill.
# The free space is filled with 0xab first, so that clusters writeback
# allocates hold old data whichever ones it picks.
KILLED_ARG=sync
KILLED_FILL=1
. "$HARNESS/killed_short_write.sh"
