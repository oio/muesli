"""The release files, as the download routes and the mirror both see them.

One folder holds `appcast.xml` (the Sparkle feed) and up to three
`muesli-<version>.dmg`. Only those names exist for the gateway: anything else
in the folder is never served.
"""

import os
import re
import stat

APPCAST = "appcast.xml"
# Use with fullmatch: `$` would also accept a trailing newline.
DMG = re.compile(r"muesli-([0-9]{1,6}(?:\.[0-9]{1,6}){1,3})\.dmg")


def version(name):
    """(1, 0, 10) for "muesli-1.0.10.dmg"; None for any other name."""
    match = DMG.fullmatch(name)
    return tuple(int(part) for part in match.group(1).split(".")) if match else None


def dmgs(folder):
    """The DMGs in the folder, newest version first. Links are left out."""
    try:
        names = os.listdir(folder)
    except OSError:
        return []
    found = []
    for name in names:
        if version(name) is None:
            continue
        try:
            if stat.S_ISREG(os.lstat(os.path.join(folder, name)).st_mode):
                found.append(name)
        except OSError:
            pass
    return sorted(found, key=version, reverse=True)


def open_file(folder, name):
    """Open one release file for reading. Return (file, its stat), or None when
    it is not there or is not a plain file. `name` must already be checked: the
    appcast or a DMG name. The folder may be a link (the mirror switches
    releases that way); the file may not."""
    if name != APPCAST and version(name) is None:
        return None
    try:
        fd = os.open(os.path.join(folder, name), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return None
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode):
        os.close(fd)
        return None
    return os.fdopen(fd, "rb"), info
