#!/usr/bin/env python3
"""Durable cache downloads; resume working-copy sync only through the signed core."""
import argparse
import contextlib
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path
import signal
import sqlite3
import stat
import subprocess
import sys
import tempfile
import threading
import time

sys.dont_write_bytecode = True
DEFAULT_QUEUE = Path.home() / 'Library/Application Support/ResearchSync/download-queue'
MAX_READERS = 4
MAX_ATTEMPTS = 3


def _connect(folder, create=True):
    folder = Path(folder)
    if create:
        folder.mkdir(parents=True, exist_ok=True, mode=0o700)
    if folder.is_symlink() or folder.stat().st_uid != os.getuid():
        raise OSError('下载队列目录不安全')
    path = folder / 'queue.sqlite3'
    if path.is_symlink():
        raise OSError('下载队列不能是符号链接')
    if create:
        fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        os.close(fd)
    connection = sqlite3.connect(str(path) if create else 'file:' + str(path) + '?mode=ro',
                                 uri=not create, timeout=10)
    connection.row_factory = sqlite3.Row
    if create:
        connection.execute('PRAGMA journal_mode=WAL')
        connection.execute('PRAGMA synchronous=NORMAL')
        connection.executescript('''
        CREATE TABLE IF NOT EXISTS jobs (
            id TEXT PRIMARY KEY, config TEXT NOT NULL, pair TEXT NOT NULL,
            local_root TEXT NOT NULL, cloud_root TEXT NOT NULL, name TEXT NOT NULL,
            state TEXT NOT NULL, requested_ns INTEGER NOT NULL,
            attempts INTEGER NOT NULL DEFAULT 0, next_attempt REAL NOT NULL DEFAULT 0,
            error TEXT NOT NULL DEFAULT '', run_id TEXT, stop_file TEXT);
        CREATE INDEX IF NOT EXISTS jobs_state ON jobs(state, next_attempt);
        CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value INTEGER);
        ''')
        columns = {row[1] for row in connection.execute('PRAGMA table_info(jobs)')}
        for name in ('direction', 'resume_state'):
            if name not in columns:
                connection.execute("ALTER TABLE jobs ADD COLUMN " + name + " TEXT NOT NULL DEFAULT ''")
    return connection


def _safe_name(name):
    path = Path(name)
    if not name or '\0' in name or path.is_absolute() or '..' in path.parts or str(path) == '.':
        raise ValueError('不安全的下载相对路径')
    return path.as_posix()


def enqueue(config, pair, local_root, cloud_root, name, *, queue=None,
            run_id=None, stop_file=None, direction=None, start=True):
    """Called only after the sync engine's exclusions and content-needed checks."""
    queue = Path(queue or DEFAULT_QUEUE)
    name = _safe_name(name)
    if direction not in (None, 'merge', 'download', 'upload'):
        raise ValueError('无效的同步方向')
    payload = [str(Path(config).absolute()), str(pair).lower(), str(local_root), str(cloud_root), name]
    identity = hashlib.sha256(json.dumps(payload, ensure_ascii=False).encode()).hexdigest()
    with contextlib.closing(_connect(queue)) as db, db:
        db.execute('''INSERT INTO jobs(id,config,pair,local_root,cloud_root,name,state,requested_ns,run_id,stop_file)
            VALUES(?,?,?,?,?,?,'queued',?,?,?) ON CONFLICT(id) DO UPDATE SET
            state=CASE WHEN jobs.state IN ('queued','downloading') THEN jobs.state ELSE 'queued' END,
            requested_ns=excluded.requested_ns,
            attempts=CASE WHEN jobs.state IN ('queued','downloading') THEN jobs.attempts ELSE 0 END,
            next_attempt=CASE WHEN jobs.state IN ('queued','downloading') THEN jobs.next_attempt ELSE 0 END,
            error=CASE WHEN jobs.state IN ('queued','downloading') THEN jobs.error ELSE '' END,
            run_id=excluded.run_id,stop_file=excluded.stop_file''',
            (identity, *payload, time.time_ns(), run_id, str(stop_file) if stop_file else None))
        # A newer explicit direction supersedes older, unstarted continuations.
        db.execute("UPDATE jobs SET resume_state='cancelled' WHERE config=? AND pair=? AND direction!=? AND resume_state='waiting'",
                   (payload[0], payload[1], direction or ''))
        db.execute("UPDATE jobs SET direction=?,resume_state=? WHERE id=?",
                   (direction or '', 'waiting' if direction else '', identity))
    if start:
        ensure_worker(queue)
    return identity


def _lock(folder):
    fd = os.open(Path(folder) / 'worker.lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(fd)
        return None
    return fd


def ensure_worker(queue=None):
    queue = Path(queue or DEFAULT_QUEUE)
    if not (queue / 'queue.sqlite3').is_file():
        return False
    fd = _lock(queue)
    if fd is None:
        return False
    try:
        process = subprocess.Popen([sys.executable, str(Path(__file__).resolve()), '--worker', str(queue), '--lock-fd', str(fd)],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            pass_fds=(fd,), start_new_session=True)
        threading.Thread(target=process.wait, daemon=True).start()
    finally:
        os.close(fd)
    return True


def status(queue=None):
    queue = Path(queue or DEFAULT_QUEUE)
    result = {'queued': 0, 'downloading': 0, 'resuming': 0, 'failed': 0, 'errors': []}
    if not (queue / 'queue.sqlite3').is_file():
        return result
    with contextlib.closing(_connect(queue, create=False)) as db:
        for row in db.execute('SELECT state,COUNT(*) AS n FROM jobs GROUP BY state'):
            if row['state'] in ('queued', 'downloading', 'failed'):
                result[row['state']] = row['n']
        columns = {row[1] for row in db.execute('PRAGMA table_info(jobs)')}
        if 'resume_state' in columns:
            result['resuming'] = db.execute("SELECT COUNT(*) FROM jobs WHERE state='complete' AND resume_state IN ('waiting','running')").fetchone()[0]
            result['failed'] = db.execute("SELECT COUNT(*) FROM jobs WHERE state='failed' OR resume_state='failed'").fetchone()[0]
            errors = "state='failed' OR resume_state='failed'"
        else:
            errors = "state='failed'"
        result['errors'] = [r['error'] for r in db.execute(
            "SELECT error FROM jobs WHERE " + errors + " ORDER BY requested_ns DESC LIMIT 3")]
    return result


def cancel_all(queue=None):
    queue = Path(queue or DEFAULT_QUEUE)
    if not (queue / 'queue.sqlite3').is_file():
        return 0
    with contextlib.closing(_connect(queue)) as db, db:
        count = db.execute("SELECT COUNT(*) FROM jobs WHERE state IN ('queued','downloading')").fetchone()[0]
        count += db.execute("SELECT COUNT(*) FROM jobs WHERE state='complete' AND resume_state IN ('waiting','running')").fetchone()[0]
        db.execute("INSERT OR REPLACE INTO settings VALUES('stop_ns',?)", (time.time_ns(),))
        db.execute("UPDATE jobs SET state='cancelled',error='用户已停止下载请求' WHERE state='queued'")
        db.execute("UPDATE jobs SET resume_state='cancelled' WHERE resume_state IN ('waiting','running')")
        for token in queue.glob('resume-*.json'):
            token.unlink(missing_ok=True)
    return count


def _stopped(db, job):
    row = db.execute("SELECT value FROM settings WHERE key='stop_ns'").fetchone()
    if row and job['requested_ns'] <= row[0]:
        return True
    if job['run_id'] and job['stop_file']:
        try:
            path = Path(job['stop_file'])
            if not path.is_symlink() and path.stat().st_size < 4096:
                return json.loads(path.read_text()).get('runID') == job['run_id']
        except (OSError, ValueError):
            pass
    return False


def _stamp(paths):
    result = []
    for path in paths:
        info = Path(path).lstat()
        result.append((str(path), info.st_dev, info.st_ino, info.st_size,
                       info.st_mtime_ns, info.st_ctime_ns, getattr(info, 'st_flags', 0)))
    return tuple(result)


def validate(job):
    """Re-read the real root policy and local cloud-only settings before each request."""
    import pathsync_cli as cli
    snapshot = cli.policy(job['config'])
    pair = cli.select_pair(snapshot['pairs'], job['pair'])
    if not pair['enabled'] or not pair['configured']:
        raise ValueError('路径组已停用')
    if (Path(pair['localPath']).resolve() != Path(job['local_root']).resolve()
            or Path(pair['cloudPath']).resolve() != Path(job['cloud_root']).resolve()):
        raise ValueError('路径组目录已改变，旧下载请求已取消')
    name = _safe_name(job['name'])
    root = Path(pair['cloudPath']).resolve()
    path = root / name
    check, _ = cli.check_path(snapshot, path)
    if check['classification'] != 'cloud_mirror' or check['pair']['id'].lower() != job['pair'].lower():
        raise ValueError(check['reason'])
    if not stat.S_ISREG(path.lstat().st_mode):
        raise ValueError('仅下载普通文件，不跟随符号链接')
    paths = [Path(job['config']), Path(snapshot['source'])]
    return root, name, paths, _stamp(paths)


def is_placeholder(path):
    return bool(getattr(Path(path).lstat(), 'st_flags', 0) & 0x40000000)


def _read_file(job):
    root, name, _, _ = validate(job)
    if sys.platform == 'darwin':
        library = ctypes.CDLL(None, use_errno=True)
        if library.setiopolicy_np(3, 0, 2) != 0:
            raise OSError(ctypes.get_errno(), '无法启用 OneDrive 按需下载')
    def timeout(_signum, _frame):
        raise TimeoutError('OneDrive 下载超过后台请求的最长等待时间')
    previous_alarm = signal.signal(signal.SIGALRM, timeout)
    signal.alarm(7200)
    directory = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        parts = Path(name).parts
        for part in parts[:-1]:
            child = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory)
            os.close(directory); directory = child
        fd = os.open(parts[-1], os.O_RDONLY | os.O_NOFOLLOW, dir_fd=directory)
        with os.fdopen(fd, 'rb') as source:
            if not stat.S_ISREG(os.fstat(source.fileno()).st_mode):
                raise OSError('不是普通文件')
            while source.read(1024 * 1024):
                pass
    finally:
        os.close(directory)
        signal.alarm(0)
        signal.signal(signal.SIGALRM, previous_alarm)


def _summary(queue):
    value = status(queue)
    destination = Path(queue) / 'summary.json'
    try:
        if not destination.is_symlink() and json.loads(destination.read_text()) == value:
            return
    except (OSError, ValueError):
        pass
    handle, temporary = tempfile.mkstemp(prefix='.summary-', dir=queue)
    try:
        with os.fdopen(handle, 'w') as stream:
            json.dump(value, stream, ensure_ascii=False)
        os.replace(temporary, Path(queue) / 'summary.json')
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def _stop_resumed_sync(process):
    """Request a cooperative stop only for our own native sync process."""
    import pathsync_cli as cli
    try:
        active = json.loads((cli.SUPPORT / 'active-sync.json').read_text())
        if active.get('pid') != process.pid:
            return
        handle, name = tempfile.mkstemp(prefix='stop-sync.', dir=cli.SUPPORT)
        try:
            with os.fdopen(handle, 'w') as stream:
                json.dump(active, stream)
            os.replace(name, cli.SUPPORT / 'stop-sync.json')
        finally:
            if os.path.exists(name): os.unlink(name)
    except (OSError, ValueError):
        pass


def _resume_tick(db, queue, running):
    """Coalesce a pair's ready files into one normal, locked native sync."""
    import pathsync_cli as cli
    if running:
        process, jobs, token, errors = running
        cancelled = False
        for job in jobs:
            current = db.execute('SELECT * FROM jobs WHERE id=?', (job['id'],)).fetchone()
            if current and current['requested_ns'] == job['requested_ns'] and (
                    current['resume_state'] == 'cancelled' or _stopped(db, current)):
                cancelled = True
        if cancelled:
            token.unlink(missing_ok=True)
            _stop_resumed_sync(process)
        code = process.poll()
        if code is None:
            return running
        process.wait()
        errors.seek(0, os.SEEK_END)
        size = errors.tell(); errors.seek(max(0, size-1000))
        message = errors.read().decode('utf-8', 'replace').strip()
        errors.close(); token.unlink(missing_ok=True)
        state = ('cancelled' if cancelled or code == 130 else
                 'waiting' if code == 75 else 'done' if code == 0 else 'failed')
        with db:
            for job in jobs:
                db.execute("UPDATE jobs SET resume_state=?,error=? WHERE id=? AND requested_ns=? AND resume_state='running'",
                           (state, '自动继续同步未完成：' + message if state == 'failed' else '',
                            job['id'], job['requested_ns']))
        return None
    with db:
        for job in db.execute("SELECT * FROM jobs WHERE state='complete' AND resume_state='waiting'").fetchall():
            if _stopped(db, job):
                db.execute("UPDATE jobs SET resume_state='cancelled' WHERE id=?", (job['id'],))
        # Cancelled or failed cache requests cannot keep the worker alive forever.
        db.execute("UPDATE jobs SET resume_state='' WHERE state IN ('cancelled','failed') AND resume_state='waiting'")
    if cli.sync_running(cli.SUPPORT):
        return None
    candidates = db.execute("""SELECT * FROM jobs WHERE state='complete' AND resume_state='waiting'
        AND next_attempt<=? ORDER BY requested_ns""", (time.time(),)).fetchall()
    if not candidates:
        return None
    first = candidates[0]
    jobs = [dict(job) for job in candidates if (job['config'], job['pair'], job['direction']) ==
            (first['config'], first['pair'], first['direction'])]
    for job in jobs[:]:
        try:
            validate(job)
        except (OSError, ValueError) as error:
            with db: db.execute("UPDATE jobs SET resume_state='cancelled',error=? WHERE id=?", (str(error), job['id']))
            jobs.remove(job)
    if not jobs:
        return None
    token = None; errors = None
    try:
        # Token creation and cancellation serialize on the queue transaction.
        with db:
            db.execute('BEGIN IMMEDIATE')
            if any(_stopped(db, job) for job in jobs):
                return None
            handle, name = tempfile.mkstemp(prefix='resume-', suffix='.json', dir=queue)
            token = Path(name)
            with os.fdopen(handle, 'w') as stream:
                json.dump({'config': first['config'], 'pair': first['pair'],
                           'localRoot': first['local_root'], 'cloudRoot': first['cloud_root'],
                           'direction': first['direction']}, stream)
            for job in jobs:
                db.execute("UPDATE jobs SET resume_state='running' WHERE id=? AND requested_ns=?",
                           (job['id'], job['requested_ns']))
        errors = tempfile.TemporaryFile()
        flag = {'merge':'--merge', 'download':'--pull', 'upload':'--push'}[first['direction']]
        process = subprocess.Popen([str(cli.native_path()), flag, '--pair', first['pair'],
            '--config', first['config'], '--download-resume-token', str(token)],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=errors)
        return process, jobs, token, errors
    except (OSError, ValueError) as error:
        if token: token.unlink(missing_ok=True)
        if errors: errors.close()
        with db:
            for job in jobs:
                db.execute("UPDATE jobs SET resume_state='failed',error=? WHERE id=? AND requested_ns=?",
                           ('无法自动继续同步：'+str(error), job['id'], job['requested_ns']))
        return None


def worker(queue, fd=None):
    queue = Path(queue)
    fd = _lock(queue) if fd is None else fd
    if fd is None:
        return
    active = {}
    resumed = None
    stopping = [False]
    def stop(_signum, _frame):
        stopping[0] = True
    previous_term = signal.signal(signal.SIGTERM, stop)
    previous_int = signal.signal(signal.SIGINT, stop)
    db = _connect(queue)
    try:
        with db:
            db.execute("UPDATE jobs SET state='queued' WHERE state='downloading'")
            db.execute("UPDATE jobs SET resume_state='waiting' WHERE resume_state='running'")
            db.execute("DELETE FROM jobs WHERE state IN ('complete','cancelled') AND requested_ns < ?",
                       (time.time_ns()-86400*1_000_000_000,))
        idle_since = None
        while not stopping[0]:
            now = time.monotonic()
            for identity, entry in list(active.items()):
                process, job, policy_paths, stamp, last_check = entry
                job = dict(db.execute('SELECT * FROM jobs WHERE id=?', (identity,)).fetchone())
                active[identity] = (process, job, policy_paths, stamp, last_check)
                cancelled = _stopped(db, job)
                if not cancelled and now-last_check >= 2:
                    try:
                        if _stamp(policy_paths) != stamp:
                            _, _, policy_paths, stamp = validate(job)
                        active[identity] = (process, job, policy_paths, stamp, now)
                    except (OSError, ValueError):
                        cancelled = True
                if cancelled:
                    process.terminate()
                if process.poll() is None:
                    continue
                _, error = process.communicate()
                if cancelled:
                    state, message = 'cancelled', '下载请求已停止或规则已改变'
                elif process.returncode == 0:
                    state, message = 'complete', ''
                elif job['attempts'] < MAX_ATTEMPTS:
                    state, message = 'queued', error.decode('utf-8', 'replace').strip()[-500:]
                else:
                    state, message = 'failed', error.decode('utf-8', 'replace').strip()[-500:]
                with db:
                    db.execute('UPDATE jobs SET state=?,error=?,next_attempt=? WHERE id=?',
                        (state, message, time.time()+(2 if state == 'complete' else min(30, 2**job['attempts'])), identity))
                del active[identity]
            for job in db.execute("SELECT * FROM jobs WHERE state='queued' AND next_attempt<=? ORDER BY requested_ns LIMIT ?",
                                  (time.time(), MAX_READERS-len(active))).fetchall():
                identity = job['id']
                try:
                    if _stopped(db, job):
                        raise ValueError('用户已停止下载请求')
                    root, name, paths, stamp = validate(job)
                    if not is_placeholder(root/name):
                        with db: db.execute("UPDATE jobs SET state='complete',error='',next_attempt=? WHERE id=?",
                                            (time.time()+2, identity))
                        continue
                    with db:
                        db.execute("UPDATE jobs SET state='downloading',attempts=attempts+1 WHERE id=?", (identity,))
                    job = dict(db.execute('SELECT * FROM jobs WHERE id=?', (identity,)).fetchone())
                    process = subprocess.Popen([sys.executable, str(Path(__file__).resolve()), '--reader', str(queue),
                            '--job', identity, '--lock-fd', str(fd)], stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, pass_fds=(fd,))
                    active[identity] = (process, job, paths, stamp, now)
                except (OSError, ValueError) as error:
                    with db: db.execute("UPDATE jobs SET state='cancelled',error=? WHERE id=?", (str(error), identity))
            resumed = _resume_tick(db, queue, resumed)
            _summary(queue)
            pending = db.execute("SELECT COUNT(*) FROM jobs WHERE state='queued'").fetchone()[0]
            continuation = db.execute("SELECT COUNT(*) FROM jobs WHERE state='complete' AND resume_state IN ('waiting','running')").fetchone()[0]
            if not active and not pending and not resumed and not continuation:
                idle_since = idle_since or time.monotonic()
                if time.monotonic()-idle_since > 1:
                    break
            else:
                idle_since = None
            time.sleep(0.25)
    finally:
        if active or resumed:
            cancel_all(queue)
        if resumed:
            # The native core owns its cleanup and sync lock. Never kill it mid-copy.
            _stop_resumed_sync(resumed[0])
            resumed[2].unlink(missing_ok=True)
            resumed[3].close()
        for process, job, *_ in active.values():
            process.terminate()
            try: process.wait(timeout=2)
            except subprocess.TimeoutExpired: process.kill(); process.wait()
            with db: db.execute("UPDATE jobs SET state='cancelled' WHERE id=?", (job['id'],))
        _summary(queue)
        db.close()
        os.close(fd)
        signal.signal(signal.SIGTERM, previous_term)
        signal.signal(signal.SIGINT, previous_int)
        if status(queue)['queued']:
            ensure_worker(queue)


def main():
    parser = argparse.ArgumentParser()
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument('--worker', type=Path)
    group.add_argument('--reader', type=Path)
    group.add_argument('--stop', type=Path)
    parser.add_argument('--job')
    parser.add_argument('--lock-fd', type=int)
    args = parser.parse_args()
    if args.stop:
        print(json.dumps({'stopped': cancel_all(args.stop)}))
    elif args.worker:
        worker(args.worker, args.lock_fd)
    else:
        try:
            with contextlib.closing(_connect(args.reader, create=False)) as db:
                job = dict(db.execute('SELECT * FROM jobs WHERE id=?', (args.job,)).fetchone())
            _read_file(job)
        finally:
            if args.lock_fd is not None:
                os.close(args.lock_fd)
            # If the supervisor crashed, the last reader restarts the queue.
            snapshot = status(args.reader)
            if snapshot['queued'] or snapshot['downloading']:
                ensure_worker(args.reader)


if __name__ == '__main__':
    main()
