#!/usr/bin/python3 -I
# journal-upkeep.py: compresses and deletes old MetaTrader journal files, as MT_LOG_COMPRESS_DAYS
# and MT_LOG_DELETE_DAYS say (init-mt-access validates them). svc-mt-journal runs it as the
# desktop user, once at start and then every hour.
#
# MetaTrader starts a journal file a day (logs/YYYYMMDD.log) and never deletes one; a day of tick
# warnings can pass 400 MB, which gzip shrinks about 20 times. A file's age comes from the date in
# its name, in the container's time zone. Today's and yesterday's files, and the file the status
# reader (status.py) is in, are never touched. The reader catches up first, so nothing it hasn't
# read is compressed away from it.

import contextlib
import datetime
import gzip
import os
import re
import shutil
import stat
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import status  # noqa: E402

DAY_FILE = re.compile(r"(\d{8})\.log(\.gz)?")
LEFTOVER = re.compile(r"\d{8}\.log\.gz\.tmp")


def setting(name):
    """Whole days, 1 to 3650, or None when unset."""
    value = os.environ.get(name, "")
    if not value:
        return None
    if not value.isdigit() or not 1 <= int(value) <= 3650:
        raise ValueError(f"{name} must be a whole number of days, 1 to 3650: {value!r}")
    return int(value)


def age(name, today):
    try:
        return (today - datetime.datetime.strptime(name[:8], "%Y%m%d").date()).days
    except ValueError:
        return None


def catch_up():
    """Lets the status reader read to the end first; returns the file its cursor is in."""
    now = time.time()
    with status.locked(status.REPORT_LOCK_WAIT) as mine:
        state = status.load_state()
        if mine:
            status.read_journal(state, now)
            status.save_state(state)
    return state["file"]


def compress(path, info):
    """path.gz from path, written whole under a temporary name before path goes."""
    tmp = f"{path}.gz.tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o644)
    with open(path, "rb") as source, os.fdopen(fd, "wb") as raw:
        # Level 6, gzip's own default: on a 414 MB day, 4 s and 19 MB; level 9 takes 16 s for 17 MB.
        with gzip.GzipFile(os.path.basename(path), "wb", 6, raw, int(info.st_mtime)) as packed:
            shutil.copyfileobj(source, packed, 1 << 20)
        raw.flush()
        os.fsync(raw.fileno())
    os.utime(tmp, ns=(info.st_atime_ns, info.st_mtime_ns))
    os.replace(tmp, f"{path}.gz")
    os.unlink(path)
    return os.lstat(f"{path}.gz").st_size


def days_text(days):
    return "1 day" if days == 1 else f"{days} days"


def size_text(size):
    return f"{size / 1e6:.1f} MB" if size >= 1e6 else f"{size / 1e3:.1f} kB"


def upkeep(compress_days, delete_days, today):
    try:
        names = sorted(os.listdir(status.LOGS))
    except FileNotFoundError:
        return
    cursor = catch_up()
    # A compression cut short left its temporary file: remove it, and compress that day again.
    for name in names:
        path = os.path.join(status.LOGS, name)
        with contextlib.suppress(FileNotFoundError):
            if LEFTOVER.fullmatch(name) and stat.S_ISREG(os.lstat(path).st_mode):
                os.unlink(path)
    compressed, before, after, deleted = 0, 0, 0, 0
    for name in names:
        m = DAY_FILE.fullmatch(name)
        days = age(name, today) if m else None
        # Before the cursor only: an empty cursor means the reader hasn't caught up, so wait.
        if days is None or days < 2 or not cursor or f"{m[1]}.log" >= cursor:
            continue
        path = os.path.join(status.LOGS, name)
        try:
            info = os.lstat(path)
            if not stat.S_ISREG(info.st_mode):
                continue
            if delete_days is not None and days > delete_days:
                os.unlink(path)
                deleted += 1
            elif compress_days is not None and days > compress_days and not m[2]:
                after += compress(path, info)
                before += info.st_size
                compressed += 1
        except FileNotFoundError:
            continue
        except OSError as error:
            print(f"[mt-journal] WARNING: {name} was left as it is: {error.strerror}.")
    if compressed:
        files = "file" if compressed == 1 else "files"
        print(f"[mt-journal] Compressed {compressed} journal {files} older than {days_text(compress_days)}"
              f" ({size_text(before)} -> {size_text(after)}).")
    if deleted:
        files = "file" if deleted == 1 else "files"
        print(f"[mt-journal] Deleted {deleted} journal {files} older than {days_text(delete_days)}.")


def main():
    try:
        compress_days = setting("MT_LOG_COMPRESS_DAYS")
        delete_days = setting("MT_LOG_DELETE_DAYS")
    except ValueError as error:
        print(f"[mt-journal] {error}")
        return 2
    if compress_days is None and delete_days is None:
        return 0
    try:
        upkeep(compress_days, delete_days, datetime.date.today())
    except (OSError, ValueError) as error:
        print(f"[mt-journal] WARNING: the journal's upkeep stopped: {error}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
