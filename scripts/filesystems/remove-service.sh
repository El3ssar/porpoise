#!/bin/sh
# Remove only the drive service. Leave Porpoise and all mount points alone.
set -eu
[ "$(/usr/bin/id -u)" = 0 ] || { echo "Run with sudo to remove the system service." >&2; exit 1; }
if /sbin/mount | /usr/bin/grep -q ' on /Volumes/Porpoise-' ||
   /usr/bin/pgrep -x 'ntfs-3g|fuse2fs' >/dev/null; then
    echo "Eject NTFS and ext4 volumes before removing the service." >&2
    exit 1
fi
if /bin/launchctl print system/app.porpoise.drives >/dev/null 2>&1; then
    /bin/launchctl bootout system/app.porpoise.drives
fi
/bin/rm -f /Library/LaunchDaemons/app.porpoise.drives.plist
dir=/Library/PrivilegedHelperTools/app.porpoise.drives
[ -d "$dir" ] || exit 0
[ ! -L "$dir" ] && [ ! -L "$dir/licenses" ] || exit 1
/bin/rm -f "$dir/drive-control" "$dir/ext4-control" "$dir/drive-service" "$dir/ntfs-3g" "$dir/fuse2fs"
for file in DarwinFUSE-MIT.txt ntfs-3g-COPYING.txt ntfs-3g-COPYING.LIB.txt e2fsprogs-NOTICE.txt; do
    /bin/rm -f "$dir/licenses/$file"
done
/bin/rmdir "$dir/licenses" "$dir"
