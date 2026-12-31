#!/usr/bin/env python3
"""Bidirectional transfer against two isolated local PostgreSQL 17 volumes."""
import contextlib
import hashlib
import json
import struct
import os
from pathlib import Path
import selectors
import subprocess
import sys
import tempfile
import time
import warnings
import zipfile

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / 'scripts'), str(ROOT / 'tests')]
from db import Cluster, require, pack, storage_migrations
from roundtrip import dispose_and_check, inspect_storage, rows


TEST_OVERRIDES = {
    'TRACE_TEST_NATIVE',
    'TRACE_TEST_AUTO_FAIL', 'TRACE_TEST_CLOCK_FILE', 'TRACE_TEST_DOCKER_UNAVAILABLE',
    'TRACE_TEST_MIGRATION_FAIL', 'TRACE_TEST_NOW', 'TRACE_TEST_RENAME_FAULT',
    'TRACE_TEST_SCHEMA', 'TZ',
}


def local_docker():
    host = os.environ.get('DOCKER_HOST')
    require(not host or host.startswith('unix:///'), 'Нужен локальный Unix-сокет Docker')
    if os.environ.get('DOCKER_CONTEXT') or not host:
        host = subprocess.check_output(
            ['docker', 'context', 'inspect', '--format', '{{(index .Endpoints "docker").Host}}'],
            text=True, timeout=8,
        ).strip()
    require(host.startswith('unix:///') and Path(host[len('unix://'):]).is_socket(),
            'Нужен локальный Unix-сокет Docker')
    return host


class Core:
    def __init__(self, process):
        self.process = process
        self.transcript = bytearray()
        self.buffer = bytearray()
        self.stages = []

    def send(self, **values):
        self.process.stdin.write(json.dumps(dict(v=1, **values)).encode() + b'\n')
        self.process.stdin.flush()

    def read(self, timeout=20):
        deadline = time.monotonic() + timeout
        with selectors.DefaultSelector() as selector:
            selector.register(self.process.stdout, selectors.EVENT_READ)
            while b'\n' not in self.buffer:
                require(selector.select(max(0, deadline - time.monotonic())), 'Нет ответа trace-core')
                chunk = os.read(self.process.stdout.fileno(), 65536)
                if not chunk:
                    return None
                self.transcript.extend(chunk)
                self.buffer.extend(chunk)
                require(len(self.buffer) < 2 * (1 << 20), 'Слишком большой ответ trace-core')
        line, _, rest = self.buffer.partition(b'\n')
        self.buffer = bytearray(rest)
        try:
            return json.loads(line)
        except (UnicodeError, ValueError):
            raise AssertionError('Повреждён ответ trace-core') from None

    def final(self, id, *, error=None, crash=False):
        while True:
            frame = self.read()
            if frame is None:
                require(crash and self.process.wait(timeout=4) == 75,
                        'Не получен ответ или ожидаемая инъекция падения')
                return None
            require(frame.get('id') == id and frame.get('v') == 1, 'Неверный ID ответа')
            if frame.get('event') == 'progress':
                require('ok' not in frame and isinstance(frame.get('stage'), str), 'Неверный кадр прогресса')
                self.stages.append(frame['stage'])
                continue
            require(not crash, 'Инъекция не остановила helper')
            if error is not None:
                require(frame.get('ok') is False and frame.get('error', {}).get('code') == error,
                        f'Ожидалась ошибка {error} для запроса {id}')
                return None
            if frame.get('ok') is not True:
                # Error codes are public protocol values. Keep details and data out of logs.
                code = frame.get('error', {}).get('code')
                raise AssertionError(f'Запрос {id} завершился ошибкой {code}')
            return frame['result']

    def request(self, method, *, error=None, crash=False, **params):
        self.stages.clear()
        self.send(id=method, method=method, params=params)
        return self.final(method, error=error, crash=crash)


@contextlib.contextmanager
def core(binary, cluster, *, forbidden_stderr=(), **override):
    temp = Path(tempfile.gettempdir())
    home = cluster.home.resolve()
    require(home.parent.parent == temp.resolve() and home.parent.name.startswith('trace-core-test-')
            and cluster.project.startswith('trace_test_') and cluster.port not in {55432, 55433},
            'Ожидался временный профиль приёмки')
    require(override.keys() <= TEST_OVERRIDES, 'Неподдерживаемая настройка тестового helper')
    docker_host = local_docker()
    (home / '.trace-test').write_text(f'Trace test profile\n{cluster.port}\n')
    secret = cluster.password.read_bytes().strip()
    with tempfile.TemporaryDirectory(prefix='trace-helper-home-') as isolated_home, tempfile.TemporaryFile() as errors:
        env = dict(
            HOME=isolated_home, CFFIXED_USER_HOME=isolated_home, TMPDIR=str(temp),
            PATH=os.environ.get('PATH', os.defpath), DOCKER_HOST=docker_host, GOTELEMETRY='off',
            TRACE_TEST_HOME=str(cluster.home), TRACE_TEST_PORT=str(cluster.port), TRACE_TEST_PROJECT=cluster.project,
            **override,
        )
        process = subprocess.Popen([binary], env=env, stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=errors)
        client = Core(process)
        try:
            hello = client.request('hello')
            require(isinstance(hello, dict) and hello.get('profile') == 'test' and hello.get('protocol') == 1,
                    'Ожидались профиль test и протокол 1')
            yield client
        finally:
            try:
                process.stdin.close()
            except BrokenPipeError:
                pass
            try:
                process.wait(timeout=12)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=4)
                raise AssertionError('Helper не остановился по EOF')
            finally:
                client.transcript.extend(process.stdout.read())
                process.stdout.close()
                errors.seek(0)
                stderr = errors.read()
                require(secret not in client.transcript and secret not in stderr and
                        all(marker not in stderr for marker in (*forbidden_stderr, 'Проверить контракт'.encode())),
                        'Секрет или синтетический текст попал в диагностику')


def mutate(source, target, kind):
    raw = source.read_bytes()
    marker, version, flags, length, size = struct.unpack('>8sHHIQ', raw[:24])
    require((marker, version, flags) == (b'TRCEBKP\0', 2, 0), 'Ожидался контейнер Trace Backup v2')
    require(len(raw) == 24 + length + size + 32, 'Неверные границы секций')
    require(hashlib.sha256(raw[:-32]).digest() == raw[-32:], 'Не совпал SHA-256 копии')
    parsed = json.loads(raw[24:24 + length])
    dump = raw[24 + length:-32]
    if kind == 'trailer':
        target.write_bytes(raw[:-1] + bytes([raw[-1] ^ 1]))
        return
    if kind == 'date':
        parsed['created'] = '2027-01-02T03:04:05Z'
        manifest = json.dumps(parsed).encode()
        data = struct.pack('>8sHHIQ', marker, version, flags, len(manifest), size) + manifest + dump
        target.write_bytes(data + hashlib.sha256(data).digest())
        return
    if kind == 'hash':
        dump = dump[:-1] + bytes([dump[-1] ^ 1])
    parsed['format'] = 99 if kind == 'foreign' else 1
    manifest = json.dumps(parsed).encode()
    with zipfile.ZipFile(target, 'x', compression=zipfile.ZIP_STORED) as z:
        z.writestr('manifest.json', manifest)
        z.writestr('database.dump', dump)
        if kind == 'duplicate':
            with warnings.catch_warnings():
                warnings.simplefilter('ignore', UserWarning)
                z.writestr('database.dump', dump)


def verify_health(client, cluster):
    health = client.request('health')
    require(health['connected'] is True and health['profile'] == 'test'
            and health['schema'] == 3 and health['database'] == cluster.state()['database']
            and health['workspace'] == cluster.verify(health['database']), 'Неверный health после переключения')
    return health


def wait_for(predicate):
    deadline = time.monotonic() + 10
    while not predicate():
        require(time.monotonic() < deadline, 'PostgreSQL не дошёл до ожидаемого состояния')
        time.sleep(0.05)


def cancel_export(binary, cluster, target):
    database = cluster.state()['database']
    container = cluster.compose('ps', '-q', 'db').decode().strip()
    appname = 'trace-acceptance-block'
    blocker = subprocess.Popen(
        ['docker', 'exec', '-i', '-e', f'PGAPPNAME={appname}', container,
         'psql', '-Xq', '-U', 'postgres', '-d', database, '-f', '-'],
        stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    blocker.stdin.write(b'BEGIN; LOCK TABLE public.entries IN ACCESS EXCLUSIVE MODE; SELECT pg_sleep(60); ROLLBACK;\n')
    blocker.stdin.close()

    def activity(condition):
        return cluster.sql(f'SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE {condition});', admin=True) == 't'

    try:
        wait_for(lambda: activity(f"application_name='{appname}' AND wait_event='PgSleep'"))
        with core(binary, cluster) as client:
            # Health and export preflight must not open the locked table while inspecting schema metadata.
            require(client.request('health')['connected'] is True, 'Проверка схемы ждёт занятую таблицу')
            client.send(id='cancel-dump', method='backup.export', params={'directory': str(target)})
            wait_for(lambda: activity("application_name LIKE 'trace-maint-%' AND wait_event_type='Lock'"))
            client.send(id='cancel-dump', event='cancel')
            client.final('cancel-dump', error='CANCELLED')
            require('dump' in client.stages, 'Экспорт был отменён до pg_dump')
            require(not activity("application_name LIKE 'trace-maint-%'"), 'После отмены осталась сессия pg_dump')
            require(client.request('health')['connected'] is True, 'Отмена остановила сеанс ядра')
    finally:
        cluster.sql(f"SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name='{appname}';",
                    admin=True)
        blocker.wait(timeout=8)


def test_transfer(binary, a, b, root):
    old_a, old_b = a.state()['database'], b.state()['database']
    a.sql((ROOT / 'tests/fixture.sql').read_text(), old_a, transaction=True)
    source_rows = rows(a)
    empty_rows = rows(b)
    require(all(value == '[]' for value in empty_rows[1:]), 'Профиль B не пуст')
    exports = root / 'Go exports'
    exports.mkdir()

    with core(binary, b) as client:
        empty = client.request('backup.export', directory=str(exports))
        require(client.stages == ['dump', 'pack', 'verify'], 'Не получены этапы экспорта')
    a.restore(Path(empty['path']))
    require(rows(a) == empty_rows, 'Go → Python: пустая база изменилась')
    a.rollback()
    require(rows(a) == source_rows, 'Python rollback потерял исходную базу A')

    source = a.export(root / 'Python exports')
    with core(binary, b) as client:
        approval = client.request('backup.inspect', path=str(source))
        approved = approval['fingerprint']
        require(approval['manifest']['workspace'] == a.verify(old_a), 'Не совпал workspace архива')
        pointer = b.active.read_bytes()
        databases = b.databases()
        require(approval['manifest']['format'] == 2 and empty['manifest']['format'] == 2,
                'Новые экспорты должны использовать формат 2')
        legacy = root / 'legacy.tracebackup'
        mutate(source, legacy, 'legacy')
        old = client.request('backup.inspect', path=str(legacy))
        require(old['manifest'] == dict(approval['manifest'], format=1), 'Изменились метаданные ZIP v1')
        for kind in ('hash', 'duplicate', 'foreign', 'trailer'):
            invalid = root / f'{kind}.tracebackup'
            mutate(source, invalid, kind)
            client.request('backup.inspect', path=str(invalid), error='BAD_ARCHIVE')
        replacement = root / 'different date.tracebackup'
        mutate(source, replacement, 'date')
        updated = client.request('backup.inspect', path=str(replacement))
        require(updated['fingerprint'] != approved, 'Замена копии не изменила fingerprint')
        client.request('backup.restore', path=str(replacement), fingerprint=approved,
                       confirmed=True, error='BAD_ARCHIVE')
        require(b.active.read_bytes() == pointer and b.databases() == databases,
                'Отказ проверки создал базу или изменил выбор')

        with core(binary, b) as other:
            verify_health(other, b)
            client.request('backup.restore', path=str(source), fingerprint=approved, confirmed=True, error='BUSY')
        require(b.active.read_bytes() == pointer and b.databases() == databases,
                'Вторая открытая копия не защитила базу')

        imported = client.request('backup.restore', path=str(source), fingerprint=approved, confirmed=True)
        require(rows(b) == source_rows and rows(b, old_b) == empty_rows,
                'Python → Go изменил данные или предыдущую БД')
        require(client.stages == ['verify', 'restore', 'validate', 'publish'], 'Не получены этапы импорта')
        health = verify_health(client, b)
        require(health['history'] == [old_b] and health['database'] == imported['database'],
                'Записана неверная история')
        exported = client.request('backup.export', directory=str(exports))
        require(Path(exported['path']).is_file(), 'Go не опубликовал подтверждённую копию')
        rolled = client.request('backup.rollback', database=old_b, confirmed=True)
        require(rolled['database'] == old_b and rows(b) == empty_rows
                and rows(b, imported['database']) == source_rows, 'Go rollback не сохранил обе базы')

    a.restore(Path(exported['path']))
    require(rows(a) == source_rows, 'Go → Python: связи, Unicode или бинарное вложение изменились')
    a.rollback()

    bad_db = a.newdb()
    a.sql((ROOT / 'backend/migrations/001_init.sql').read_text(), bad_db, transaction=True)
    workspace = a.verify(bad_db)
    a.sql('ALTER TABLE public.attachments DROP COLUMN content; ALTER TABLE public.entries DROP COLUMN created_at;', bad_db)
    bad_dump = root / 'missing-columns.dump'
    with bad_dump.open('xb') as file:
        a.compose('exec', '-T', 'db', 'pg_dump', '-U', 'trace_app', '-d', bad_db, '--format=custom',
                  '--no-owner', '--no-acl', stdout=file)
    bad_source = root / 'missing-columns.tracebackup'
    pack(bad_dump, bad_source, workspace, schema=1)
    pointer = b.active.read_bytes()
    try:
        b.restore(bad_source)
    except subprocess.CalledProcessError:
        pass
    else:
        raise AssertionError('Python принял восстановленную базу без обязательных столбцов')
    with core(binary, b) as client:
        bad_approval = client.request('backup.inspect', path=str(bad_source))['fingerprint']
        client.request('backup.restore', path=str(bad_source), fingerprint=bad_approval,
                       confirmed=True, error='INCOMPATIBLE_SCHEMA')
        verify_health(client, b)
    require(b.active.read_bytes() == pointer and rows(b) == empty_rows and rows(a) == source_rows,
            'Невалидная внутренняя схема изменила активные данные')

    # A complete ledger alone does not prove that the search indexes exist.
    damaged = a.newdb()
    a.sql(a.registry[0][2], damaged, transaction=True)
    storage_migrations.migrate_candidate(a, damaged, 1)
    workspace = a.verify(damaged)
    literal = """CREATE INDEX entries_search_literal ON public.entries USING gin
        (public.trace_search_hex(lower((CASE WHEN NOT private THEN body END)
            COLLATE pg_catalog.pg_c_utf8)) public.gin_trgm_ops)"""
    defects = (
        ('missing-index', ''),
        ('wrong-predicate', literal + ' WHERE private;'),
        ('wrong-expression', literal.replace('THEN body', 'THEN kind') + ' WHERE NOT private;'),
        ('wrong-opclass', """CREATE INDEX entries_search_literal ON public.entries USING gin
                            (to_tsvector('pg_catalog.russian'::regconfig, body)) WHERE NOT private;"""),
    )
    for defect, replacement in defects:
        a.sql('DROP INDEX IF EXISTS public.entries_search_literal; ' + replacement, damaged)
        bad_dump = root / (defect + '.dump')
        with bad_dump.open('xb') as file:
            a.compose('exec', '-T', 'db', 'pg_dump', '-U', 'trace_app', '-d', damaged, '--format=custom',
                      '--no-owner', '--no-acl', stdout=file)
        bad_source = root / (defect + '.tracebackup')
        pack(bad_dump, bad_source, workspace)
        try:
            b.restore(bad_source)
        except ValueError as exc:
            require('Неполная схема поиска' in str(exc), 'Причина отказа не связана с индексом')
        else:
            raise AssertionError(f'Python принял повреждённый индекс: {defect}')
        with core(binary, b) as client:
            bad_approval = client.request('backup.inspect', path=str(bad_source))['fingerprint']
            client.request('backup.restore', path=str(bad_source), fingerprint=bad_approval,
                           confirmed=True, error='INCOMPATIBLE_SCHEMA')
            verify_health(client, b)
        require(b.active.read_bytes() == pointer and rows(b) == empty_rows and rows(a) == source_rows,
                f'Повреждённый индекс изменил активные данные: {defect}')

    with core(binary, b, TRACE_TEST_DOCKER_UNAVAILABLE='1') as client:
        client.request('backup.export', directory=str(exports), error='DB_UNAVAILABLE')
        verify_health(client, b)
    before_cancel = set(exports.iterdir())
    cancel_export(binary, b, exports)
    require(set(exports.iterdir()) == before_cancel, 'Отменённый экспорт оставил staging или копию')

    with core(binary, b, TRACE_TEST_RENAME_FAULT='before') as client:
        client.request('backup.restore', path=str(source), fingerprint=approved, confirmed=True, crash=True)
    require(b.active.read_bytes() == pointer and rows(b) == empty_rows, 'Сбой до rename изменил рабочую базу')
    with core(binary, b) as client:
        verify_health(client, b)
        client.request('backup.restore', path=str(source), fingerprint=approved, confirmed=True)
        verify_health(client, b)
    require(rows(b) == source_rows, 'Повторный импорт после сбоя не восстановил данные')
    initial = b.state()['database']
    with core(binary, b, TRACE_TEST_RENAME_FAULT='after') as client:
        client.request('backup.restore', path=str(source), fingerprint=approved, confirmed=True, crash=True)
    require(b.state()['database'] != initial and b.state()['history'][0] == initial and rows(b) == source_rows
            and rows(b, initial) == source_rows and rows(b, old_b) == empty_rows,
            'Сбой после rename оставил неконсистентный выбор или потерял данные')
    with core(binary, b) as client:
        verify_health(client, b)


def run():
    os.umask(0o077)
    local_docker()
    with tempfile.TemporaryDirectory(prefix='trace-core-test-') as tmp, contextlib.ExitStack() as stack:
        root = Path(tmp)
        binary = root / 'trace-core'
        subprocess.run(['go', 'build', '-mod=readonly', '-tags', 'tracetest',
                        '-ldflags', '-X main.profile=test', '-o', binary, './cmd/trace-core'],
                       cwd=ROOT / 'backend', env=dict(os.environ, GOTELEMETRY='off'),
                       timeout=180, check=True)
        a, b = Cluster('test', root / 'A'), Cluster('test', root / 'B')
        require(a.port != b.port and not {a.port, b.port} & {55432, 55433}, 'Конфликт портов тестовых профилей')
        for cluster in (a, b):
            stack.callback(dispose_and_check, cluster)
            cluster.start()
        require(inspect_storage(a) != inspect_storage(b), 'Использован общий том PostgreSQL')
        test_transfer(binary, a, b, root)
    print('PASS: Python ↔ Go, empty and populated data, archive and schema validation, cancel, BUSY, rollback, rename crash recovery')


if __name__ == '__main__':
    run()
