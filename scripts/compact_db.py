#!/usr/bin/env python3
"""Disk-space steps of the backup, for n8n's SQLite database.

Usage: compact_db.py plan|compact|space <path/to/database.sqlite>
  plan     n8n may be running. Is compacting worth it and does it fit?
  compact  n8n MUST be stopped.
  space    Will the compressed backup copy fit in /tmp? Queue mode passes the
           PostgreSQL size as a third argument, for the dump written first.

Deleting executions leaves empty pages inside the file;
the file never shrinks by itself, so backups keep copying that empty space.

Runs only if more than 30% of the file AND more than 1 GB is empty, and the
disk can hold the compacted copy. Writes a new file next to the database,
checks it, then swaps it in. On any problem the original is left untouched.
Always exits 0: compaction must never fail a backup.
"""

import os
import shutil
import sqlite3
import subprocess
import sys
from contextlib import closing

MIN_EMPTY_RATIO = 0.30
MIN_EMPTY_BYTES = 1_000_000_000
SPACE_MARGIN_BYTES = 1_000_000_000  # on top of 110% of the compacted size
# ponytail: one fixed ratio for the backup's .tar.gz. The one large database
# measured compressed to 0.53 of its size.
BACKUP_RATIO = 0.5
BACKUP_MARGIN_BYTES = 1_000_000_000


def _one(db, sql):
    return db.execute(sql).fetchone()[0]


def _row_counts(db):
    names = [
        r[0]
        for r in db.execute(
            "select name from sqlite_master where type='table' "
            "and name not like 'sqlite_%' and sql not like 'CREATE VIRTUAL%'"
        )
    ]
    return {n: _one(db, f'select count(*) from "{n}"') for n in names}


def _remove(path):
    for suffix in ("", "-wal", "-shm", "-journal"):
        if os.path.exists(path + suffix):
            os.remove(path + suffix)


def _assess(db, path):
    """(should_compact, reason) from SQLite's own page counts."""
    page = _one(db, "pragma page_size")
    total = _one(db, "pragma page_count")
    empty = _one(db, "pragma freelist_count")
    empty_bytes = empty * page
    summary = f"{total * page / 1e9:.1f} GB file, {empty_bytes / 1e9:.1f} GB empty"
    if empty / max(total, 1) <= MIN_EMPTY_RATIO or empty_bytes <= MIN_EMPTY_BYTES:
        return False, f"not needed: {summary}"
    needed = (total - empty) * page * 1.1 + SPACE_MARGIN_BYTES
    free = shutil.disk_usage(os.path.dirname(os.path.abspath(path))).free
    if free < needed:
        return False, (
            f"skipped: not enough disk space ({summary}, "
            f"needs {needed / 1e9:.1f} GB, {free / 1e9:.1f} GB free)"
        )
    return True, summary


def plan(path):
    """Read-only, so it can run while n8n is up."""
    uri = "file:" + os.path.abspath(path).replace("\\", "/") + "?mode=ro"
    try:
        with closing(sqlite3.connect(uri, uri=True, timeout=30)) as db:
            yes, reason = _assess(db, path)
    except (sqlite3.Error, OSError) as e:
        return f"PLAN|no|check failed: {e}"
    return f"PLAN|{'yes' if yes else 'no'}|{reason}"


def space(path, backup_dir="/tmp", dump_bytes=0):
    """SPACE|ok, SPACE|short|<data GB>|<free GB>|<needed GB>, or unknown."""
    try:
        data = old_dump = 0
        for root, _, files in os.walk(os.path.dirname(os.path.abspath(path))):
            for name in files:
                size = os.path.getsize(os.path.join(root, name))
                if dump_bytes and name == ".queue_pg_dump.sql":
                    old_dump += size  # overwritten by the new dump
                else:
                    data += size
        # ponytail: assumes the data volume and /tmp share one disk, as on
        # every server we install.
        free = shutil.disk_usage(backup_dir).free + old_dump
    except OSError as e:
        return f"SPACE|unknown|{e}"
    data += dump_bytes
    # The dump itself takes disk space, on top of the compressed copy.
    needed = data * BACKUP_RATIO + BACKUP_MARGIN_BYTES + dump_bytes
    if free >= needed:
        return "SPACE|ok"
    return f"SPACE|short|{data / 1e9:.1f}|{free / 1e9:.1f}|{needed / 1e9:.1f}"


def n8n_is_stopped():
    """Swapping the file under a running n8n would lose its newest writes."""
    try:
        running = subprocess.run(
            ["docker", "ps", "-q", "--filter", "label=com.docker.compose.service=n8n"],
            capture_output=True,
            text=True,
            timeout=30,
            check=True,
        ).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return False
    return not running


def compact(path):
    """Returns a one-line description of what happened."""
    tmp = path + ".compact"
    _remove(tmp)  # leftover from an interrupted run
    try:
        with closing(sqlite3.connect(path, isolation_level=None, timeout=30)) as db:
            # Fold the write-ahead log into the main file first, so no stale
            # log can ever be applied on top of the swapped-in copy.
            if db.execute("pragma wal_checkpoint(TRUNCATE)").fetchone()[0] != 0:
                return "skipped: database is in use"

            should, reason = _assess(db, path)
            if not should:
                return reason
            before = os.path.getsize(path)

            journal_mode = _one(db, "pragma journal_mode")
            db.execute("vacuum into ?", (tmp,))
            expected = _row_counts(db)

        with closing(sqlite3.connect(tmp, isolation_level=None)) as new:
            if _one(new, "pragma quick_check") != "ok":
                return "failed: compacted copy did not pass the integrity check"
            if _row_counts(new) != expected:
                return "failed: compacted copy has different row counts"
            new.execute(f"pragma journal_mode={journal_mode}")

        if os.path.exists(path + "-wal") and os.path.getsize(path + "-wal") > 0:
            return "failed: database changed during compaction"

        if not n8n_is_stopped():
            return "failed: n8n is running again, original kept"

        # n8n runs as a non-root user: the new file must keep owner and mode.
        st = os.stat(path)
        if hasattr(os, "chown"):
            os.chown(tmp, st.st_uid, st.st_gid)
        os.chmod(tmp, st.st_mode & 0o777)

        os.replace(tmp, path)  # atomic: either the old file or the new one
        for suffix in ("-wal", "-shm"):
            if os.path.exists(path + suffix):
                os.remove(path + suffix)
        return f"done: {before / 1e9:.1f} GB -> {os.path.getsize(path) / 1e9:.1f} GB"
    except (sqlite3.Error, OSError) as e:
        return f"failed: {e}"
    finally:
        _remove(tmp)


if __name__ == "__main__":
    mode, db_path = sys.argv[1], sys.argv[2]
    if mode == "plan":
        print(plan(db_path))
    elif mode == "space":
        dump = int(sys.argv[3]) if len(sys.argv) > 3 else 0
        print(space(db_path, dump_bytes=dump))
    else:
        print(f"COMPACT|{compact(db_path)}")
