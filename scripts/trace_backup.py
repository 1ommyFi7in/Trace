"""Portable Trace backup. New files are binary v2, legacy ZIP v1 is read-only."""
import contextlib
import datetime
import hashlib
import json
import os
import re
import stat
import struct
import zipfile

MAGIC = b'TRCEBKP\0'
HEADER = struct.Struct('>8sHHIQ')
VERSION = 2
LIMIT = 8 * 1024**3
MAX_MANIFEST = 8192
CHUNK = 1024 * 1024
DIGEST_SIZE = hashlib.sha256().digest_size
UTC_TIMESTAMP = re.compile(r'[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?(Z|\+00:00)')
WORKSPACE_ID = re.compile(r'[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}')


def require(condition, msg):
    if not condition:
        raise ValueError(msg)


def regular_file(path, flags):
    fd = os.open(path, flags | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    try:
        require(stat.S_ISREG(os.fstat(fd).st_mode), 'Ожидался обычный файл')
        if flags & os.O_EXCL:
            os.fchmod(fd, 0o600)
    except BaseException:
        os.close(fd)
        raise
    return fd


@contextlib.contextmanager
def _new_file(path):
    # Exclusive create, never remove an existing destination on open failure.
    output = open(path, 'xb', opener=regular_file)
    identity = os.fstat(output.fileno())
    try:
        with output:
            yield output
    except BaseException:
        with contextlib.suppress(FileNotFoundError):
            if os.path.samestat(identity, os.stat(path, follow_symlinks=False)):
                os.unlink(path)
        raise


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, 'Повторяющееся поле манифеста')
        result[key] = value
    return result


def _manifest(data, version, max_schema):
    m = json.loads(data.decode('utf-8'), object_pairs_hook=unique_object)
    require(isinstance(m, dict) and set(m) == {'product', 'format', 'pg', 'schema',
            'workspace', 'created', 'sha256'}, 'Состав манифеста')
    require((m['product'], m['format'], m['pg']) == ('Trace', version, 17) and
            all(type(m[key]) is int for key in ('format', 'pg', 'schema')) and
            1 <= m['schema'] <= max_schema, 'Несовместимая версия')
    created = m['created']
    require(isinstance(created, str) and UTC_TIMESTAMP.fullmatch(created), 'Неверное время UTC')
    base, _, fraction = created.removesuffix('Z').removesuffix('+00:00').partition('.')
    datetime.datetime.fromisoformat(base + '.' + fraction.ljust(6, '0')[:6] + '+00:00')
    require(isinstance(m['workspace'], str) and WORKSPACE_ID.fullmatch(m['workspace']), 'Workspace ID')
    require(isinstance(m['sha256'], str) and re.fullmatch('[a-f0-9]{64}', m['sha256']), 'SHA-256')
    return m


def _copy_dump(source, size, target=None, envelope=None):
    checksum = hashlib.sha256()
    remaining = size
    while remaining:
        block = source.read(min(remaining, CHUNK))
        require(block, 'Неполный дамп')
        if remaining == size and envelope is not None:
            require(block.startswith(b'PGDMP'), 'Ожидался дамп PostgreSQL')
        checksum.update(block)
        if envelope is not None:
            envelope.update(block)
        if target is not None:
            target.write(block)
        remaining -= len(block)
    return checksum.hexdigest()


def pack(dump, output, workspace, *, schema):
    with open(dump, 'rb', opener=regular_file) as source:
        size = os.fstat(source.fileno()).st_size
        require(5 <= size <= LIMIT, 'Размер дампа вне лимитов')
        checksum = _copy_dump(source, size)
        source.seek(0)
        metadata = dict(product='Trace', format=VERSION, pg=17, schema=schema, workspace=workspace,
                        created=datetime.datetime.now(datetime.timezone.utc).isoformat(), sha256=checksum)
        data = json.dumps(metadata, separators=(',', ':')).encode('utf-8')
        require(len(data) <= MAX_MANIFEST, 'Размер манифеста')
        _manifest(data, VERSION, schema)
        prefix = HEADER.pack(MAGIC, VERSION, 0, len(data), size) + data
        envelope = hashlib.sha256(prefix)
        with _new_file(output) as dst:
            dst.write(prefix)
            require(_copy_dump(source, size, dst, envelope) == checksum and not source.read(1),
                    'Дамп изменился во время экспорта')
            dst.write(envelope.digest())


def _read_legacy(archive, target, max_schema):
    with zipfile.ZipFile(archive) as z:
        require(sorted(z.namelist()) == ['database.dump', 'manifest.json'], 'Состав архива')
        require(all(i.compress_type == zipfile.ZIP_STORED and not i.flag_bits & 1 and
                    i.compress_size == i.file_size for i in z.infolist()), 'Метод сжатия')
        require(0 < z.getinfo('manifest.json').file_size <= MAX_MANIFEST, 'Размер манифеста')
        size = z.getinfo('database.dump').file_size
        require(0 < size <= LIMIT, 'Размер дампа')
        m = _manifest(z.read('manifest.json'), 1, max_schema)
        with z.open('database.dump') as src, _new_file(target) as dst:
            require(_copy_dump(src, size, dst) == m['sha256'], 'Неверная контрольная сумма')
        return m


def unpack(source, target, *, max_schema):
    with open(source, 'rb', opener=regular_file) as archive:
        header = archive.read(HEADER.size)
        if header.startswith(b'PK\x03\x04'):
            archive.seek(0)
            return _read_legacy(archive, target, max_schema)
        require(len(header) == HEADER.size, 'Неполный заголовок копии')
        magic, version, flags, length, size = HEADER.unpack(header)
        require((magic, version, flags) == (MAGIC, VERSION, 0), 'Неизвестный формат копии')
        require(0 < length <= MAX_MANIFEST and 5 <= size <= LIMIT, 'Размер секции вне лимитов')
        require(os.fstat(archive.fileno()).st_size == HEADER.size + length + size + DIGEST_SIZE,
                'Неверная длина копии')
        data = archive.read(length)
        m = _manifest(data, version, max_schema)
        envelope = hashlib.sha256(header + data)
        with _new_file(target) as dst:
            require(_copy_dump(archive, size, dst, envelope) == m['sha256'], 'Неверная сумма дампа')
            require(archive.read(DIGEST_SIZE) == envelope.digest() and not archive.read(1),
                    'Неверная сумма файла')
        return m
