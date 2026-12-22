"""Own-file retention for Python and Go automatic backups; manual copies are independent."""
import datetime
import fcntl
import json
import os
import re
import stat

NAME = re.compile(r'Trace-Auto-[0-9]{8}-[0-9]{6}Z-[a-f0-9]{16}\.tracebackup')
KEEP = 7


def identity(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode):
        raise ValueError('Автоматическая копия не является обычным файлом')
    return dict(device=info.st_dev, inode=info.st_ino, size=info.st_size, mtime=info.st_mtime_ns)


def matches(directory, record):
    try:
        return all(record[key] == value for key, value in identity(directory / record['name']).items())
    except (OSError, ValueError):
        return False


def read_index(path):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    except FileNotFoundError:
        return dict(files=[])
    with os.fdopen(fd, 'r') as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size > 1024**2:
            raise ValueError('Неверный индекс автоматических копий')
        index = json.loads(source.read(1024**2+1))
    records = index.get('files') if isinstance(index, dict) else None
    seen = set()
    if not isinstance(records, list):
        raise ValueError('Неверный индекс автоматических копий')
    for record in records:
        name = record.get('name') if isinstance(record, dict) else None
        if not isinstance(name, str) or not NAME.fullmatch(name) or name in seen:
            raise ValueError('Неверное имя автоматической копии')
        if not all(type(record.get(field)) is int for field in ('device', 'inode', 'size', 'mtime')):
            raise ValueError('Неверный идентификатор автоматической копии')
        seen.add(name)
    return index


def save(cluster, atomic, *, day=''):
    directory = cluster.home / 'Backups' / 'Automatic'
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    if directory.is_symlink():
        raise ValueError('Каталог автоматических копий является ссылкой')
    fd = os.open(directory / '.automatic.lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd) as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        path = directory / 'index.json'
        index = read_index(path)
        index['files'] = [record for record in index['files'] if matches(directory, record)]
        if day and any(record.get('day') == day for record in index['files']):
            return None
        # export publishes only after checking a complete archive.
        output = cluster.export(directory, automatic=True)
        record = dict(name=output.name, created=datetime.datetime.now(datetime.timezone.utc).isoformat(),
                      **identity(output))
        if not NAME.fullmatch(output.name) or output.parent != directory.resolve():
            raise ValueError('Неверный путь автоматической копии')
        index['files'].append(record)
        if day:
            record['day'] = day
        try:
            atomic(path, json.dumps(index))
        except OSError:
            if matches(directory, record):
                output.unlink(missing_ok=True)
            raise
        while len(index['files']) > KEEP:
            oldest = index['files'][0]
            if matches(directory, oldest):
                (directory / oldest['name']).unlink()
            index['files'].pop(0)
        atomic(path, json.dumps(index))
        return output
