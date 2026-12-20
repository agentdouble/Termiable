import errno
import fcntl
import json
import os
from pathlib import Path
import shutil
import sqlite3
import sys


def sf_home():
    env = os.environ.get("SFACTORY_HOME", "").strip()
    if env:
        return Path(os.path.realpath(os.path.expanduser(env)))
    return Path(os.path.realpath(os.path.expanduser("~/.local/state/softwarefactory")))


def resolve_sf_binary():
    home = str(Path.home())
    candidates = [
        os.path.join(home, ".local/bin/sf"),
        "/opt/homebrew/bin/sf",
        "/usr/local/bin/sf",
    ]
    for candidate in candidates:
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return shutil.which("sf")


def is_lock_held(path):
    try:
        fd = os.open(str(path), os.O_RDONLY)
    except OSError:
        return False
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except OSError as exc:
            return exc.errno in (errno.EWOULDBLOCK, errno.EAGAIN)
        fcntl.flock(fd, fcntl.LOCK_UN)
        return False
    finally:
        os.close(fd)


def main():
    _ = sys.stdin.read()
    home = sf_home()
    binary = resolve_sf_binary()
    db_path = home / "factory.sqlite3"
    db_present = db_path.is_file()
    settings = {}
    projects = []

    if db_present:
        try:
            conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=0.2)
            try:
                for k, v in conn.execute("SELECT key, value FROM settings").fetchall():
                    if k is not None and v is not None:
                        settings[str(k)] = str(v)
                for n, p in conn.execute("SELECT name, profile FROM projects ORDER BY name COLLATE NOCASE").fetchall():
                    if n is not None and p is not None:
                        projects.append({"name": str(n), "profile": str(p)})
            finally:
                conn.close()
        except Exception:
            pass

    tasks_running = 0
    runs_dir = home / "runs"
    if runs_dir.is_dir():
        for item in runs_dir.iterdir():
            lock = item / "lock"
            if lock.is_file() and is_lock_held(lock):
                tasks_running += 1

    unblockers_running = 0
    ub_jobs = home / "unblock/jobs"
    if ub_jobs.is_dir():
        for item in ub_jobs.iterdir():
            if item.suffix == ".lock" and is_lock_held(item):
                unblockers_running += 1
    if unblockers_running == 0:
        legacy = home / "unblock/unblocker.lock"
        if legacy.is_file() and is_lock_held(legacy):
            unblockers_running = 1

    sys.stdout.write(json.dumps({
        "sf_binary": binary,
        "sf_home": str(home),
        "db_present": db_present,
        "settings": settings,
        "projects": projects,
        "tasks_running": tasks_running,
        "unblockers_running": unblockers_running,
    }, ensure_ascii=False))


main()
