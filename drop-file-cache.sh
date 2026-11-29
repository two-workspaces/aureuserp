#!/bin/sh
# Railway counts the kernel's cache of files the container has written or read as the
# service's memory, and with no memory pressure it is never freed: every uploaded or viewed
# attachment would stay "in use". GNU dd's iflag=nocache drops a file's cached pages
# (posix_fadvise DONTNEED). Pages still being written are kept, so sync first.
sync
find "$@" -xdev -type f -exec dd if={} iflag=nocache count=0 status=none \; 2>/dev/null
exit 0
