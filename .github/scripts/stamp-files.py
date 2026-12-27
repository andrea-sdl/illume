"""Set each tracked file's modification time from its Git content hash.

SwiftPM rebuilds what depends on a file when its time changes, and a checkout gives
every file a new time. With these times, a restored .build folder rebuilds only what
depends on changed content.
"""
import os
import subprocess

listing = subprocess.check_output(["git", "ls-files", "--stage", "-z"], text=True)
for entry in listing.split("\0")[:-1]:
    details, path = entry.split("\t", 1)
    content_hash = details.split()[1]
    seconds = int(content_hash[:7], 16)
    os.utime(path, (seconds, seconds), follow_symlinks=False)
