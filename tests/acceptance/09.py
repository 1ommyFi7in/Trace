#!/usr/bin/env python3
"""Exercise compile-time dev tools, real migrations and retention on local synthetic profiles."""
import contextlib
import datetime
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
SUPPORT = runpy.run_path(str(ROOT / 'tests' / 'acceptance' / '04.py'))
Cluster, core, require = SUPPORT['Cluster'], SUPPORT['core'], SUPPORT['require']
from db import pack, unpack

DEMO_ENTRY = '09900000-0000-4000-8000-000000000003'
USER_ATTACHMENT = '00000000-0000-4000-8000-000000000094'


def check_build_symbols(bundle, helper, *, development):
    env = dict(os.environ, GOTELEMETRY='off')
    for binary, symbols in (
        (helper, (b'local/trace/internal/store.SeedDemo', b'local/trace/internal/store.ClearDemo')),
        (bundle / 'Contents/MacOS/Trace', (b'DeveloperSettings', b'DeveloperDiagnostics')),
    ):
        command = ['go', 'tool', 'nm', binary] if binary == helper else ['xcrun', 'nm', binary]
        listing = subprocess.check_output(command, cwd=ROOT / 'backend', env=env, timeout=30)
        require(all((symbol in listing) == development for symbol in symbols),
                'Состав бинарников режима разработки не соответствует типу сборки')


def check_release(root):
    bundle = ROOT / 'build' / 'release' / 'Trace.app'
    helper = bundle / 'Contents/Helpers/trace-core'
    subprocess.run(['codesign', '--verify', '--deep', '--strict', bundle], check=True, timeout=15)
    check_build_symbols(bundle, helper, development=False)
    metadata = subprocess.check_output(['go', 'version', '-m', helper], text=True, timeout=15,
                                       env=dict(os.environ, GOTELEMETRY='off'))
    require(not any(line.lstrip().startswith(('build\tvcs=', 'build\tvcs.')) for line in metadata.splitlines()),
            'Release helper содержит VCS-метаданные рабочей копии')
    home = root / 'empty release home'
    home.mkdir()
    env = dict(HOME=str(home), CFFIXED_USER_HOME=str(home), PATH=os.defpath, GOTELEMETRY='off',
               TRACE_TEST_SCHEMA='2', TRACE_TEST_MIGRATION_FAIL='1', TRACE_TEST_AUTO_FAIL='1')
    frames = b''.join(json.dumps(dict(v=1, id=method, method=method, params={})).encode() + b'\n'
                      for method in ('hello', 'dev.seed', 'dev.clearDemo', 'dev.fault', 'dev.diagnostics'))
    process = subprocess.run([helper], input=frames, capture_output=True, env=env, timeout=8, check=True)
    responses = [json.loads(line) for line in process.stdout.splitlines()]
    require(len(responses) == 5 and responses[0]['result']['profile'] == 'prod'
            and responses[0]['result']['build'] == (ROOT / 'VERSION').read_text().split()[0]
            and all(item['error']['code'] == 'UNKNOWN_METHOD' for item in responses[1:]),
            'Release содержит команды режима разработки')
    require(not list(home.iterdir()), 'Release попытался создать профиль при закрытых dev-командах')


def check_demo(binary, cluster, root):
    database = cluster.state()['database']
    with core(binary, cluster) as first, core(binary, cluster) as second:
        first.send(id='seed1', method='dev.seed', params={})
        second.send(id='seed2', method='dev.seed', params={})
        require(sorted([first.final('seed1')['created'], second.final('seed2')['created']]) == [0, 6],
                'Параллельный seed создал дубликаты')
        diagnostics = first.request('dev.diagnostics')
        require(diagnostics['profile'] == 'test' and diagnostics['schema'] == 1
                and diagnostics['coreVersion'] == first.request('hello')['build']
                and diagnostics['postgresVersion'] // 10000 == 17 and diagnostics['connected']
                and 'demo.seed' in diagnostics['events'] and diagnostics['latencyMs'] >= 0,
                'Диагностика не отражает текущий профиль или результат seed')
        require('Пример:' not in json.dumps(diagnostics, ensure_ascii=False) and
                str(cluster.home) not in json.dumps(diagnostics, ensure_ascii=False),
                'Диагностика раскрывает данные или локальный путь')
        first.request('dev.clearDemo', error='BAD_REQUEST', confirmed=False)
        require(first.request('dev.clearDemo', confirmed=True)['removed'] == 6, 'Не очищены исходные демоданные')
        require(first.request('dev.seed')['created'] == 6, 'Нельзя повторно создать очищенный seed')

        payload = root / 'user attachment'
        payload.write_bytes(b'\x00\xffattachment')
        first.request('attachments.add', entryId=DEMO_ENTRY, id=USER_ATTACHMENT, path=str(payload))
        first.request('dev.clearDemo', confirmed=True, error='CONFLICT')
        require(first.request('attachments.list', entryId=DEMO_ENTRY)['items'][0]['id'] == USER_ATTACHMENT,
                'Очистка удалила пользовательское вложение')
        first.request('attachments.remove', entryId=DEMO_ENTRY, id=USER_ATTACHMENT)
        first.request('entries.update', id=DEMO_ENTRY, expectedRevision=1, patch={'body': 'Синтетическая правка'})
        first.request('dev.clearDemo', confirmed=True, error='CONFLICT')
        require(cluster.sql(f"SELECT body FROM public.entries WHERE id='{DEMO_ENTRY}';", database) ==
                'Синтетическая правка', 'Очистка уничтожила изменённую запись')

        first.request('dev.fault', mode='offline')
        require(first.request('health')['connected'] is False and second.request('health')['connected'] is True,
                'Fault offline затронул другой экземпляр или не сработал')
        first.request('dev.fault', mode='timeout')
        start = time.monotonic()
        require(first.request('health')['connected'] is False and time.monotonic() - start >= 4.5,
                'Fault timeout не задержал операцию')
        first.request('dev.fault', mode='off')
        require(first.request('health')['connected'] is True, 'Отмена fault не вернула подключение')


def index_files(cluster):
    folder = cluster.home / 'Backups' / 'Automatic'
    return folder, json.loads((folder / 'index.json').read_text())['files']


def import_legacy(binary, a, b, root):
    source = a.state()['database']
    legacy_workspace = a.verify(source)
    a.sql('DROP TABLE public.trace_migrations;', source)
    legacy = a.export(root / 'Legacy')
    current = b.state()['database']
    old_workspace = b.verify(current)
    pointer = b.active.read_bytes()
    before = set(b.databases())
    with core(binary, b, TRACE_TEST_SCHEMA='2', TRACE_TEST_MIGRATION_FAIL='1') as client:
        preview = client.request('backup.inspect', path=str(legacy))
        require(preview['manifest']['schema'] == 1, 'Неверно распознан legacy архив')
        approved = preview['fingerprint']
        client.request('backup.restore', path=str(legacy), confirmed=True, fingerprint=approved,
                       error='INCOMPATIBLE_SCHEMA')
        require(client.request('health')['workspace'] == old_workspace, 'Сбой изменил активную базу')
    require(b.active.read_bytes() == pointer, 'Сбой схемы изменил active.json')
    candidates = set(b.databases()) - before
    require(len(candidates) == 1, 'После сбоя нет диагностического кандидата')
    rolled = candidates.pop()
    require(b.sql("SELECT schema_version,to_regclass('public.trace_test_v2'),to_regclass('public.trace_migrations') "
                  'FROM public.trace_meta;', rolled) == '1||', 'Кандидат сохранил частичную миграцию')
    folder, numbered = index_files(b)
    require(len(numbered) == 1, 'Не опубликована автоматическая копия перед миграцией')
    saved = folder / numbered[0]['name']
    metadata = unpack(saved, root / 'old.dump', max_schema=2)
    require(metadata['schema'] == 2 and metadata['workspace'] == old_workspace,
            'Предмиграционная копия не сохраняет исходную базу')

    with core(binary, b, TRACE_TEST_SCHEMA='2') as client:
        with core(binary, b, TRACE_TEST_SCHEMA='2') as competing:
            require(competing.request('health')['connected'], 'Вторая копия не получила shared lock')
            client.request('backup.restore', path=str(legacy), confirmed=True, fingerprint=approved, error='BUSY')
        restored = client.request('backup.restore', path=str(legacy), confirmed=True, fingerprint=approved)
        health = client.request('health')
        require(health['workspace'] == restored['workspace'] == legacy_workspace and health['schema'] == 2
                and restored['database'] != current and health['history'] == [current],
                'Миграция не переключила подтверждённого кандидата')
        candidate = restored['database']
        require(b.sql('SELECT marker FROM public.trace_test_v2;', candidate) == 'synthetic migration v2'
                and b.sql('SELECT count(*) FROM public.trace_migrations;', candidate) == '2',
                'Миграция не записала тестовую таблицу и журнал')

    exported = b.export(root / 'V2')
    try:
        unpack(exported, root / 'unsupported.dump')
    except ValueError:
        pass
    else:
        raise AssertionError('Обычный Python unpack принял будущую схему')
    with core(binary, a) as client:
        client.request('backup.inspect', path=str(exported), error='BAD_ARCHIVE')

    # Python also upgrades the same legacy archive under the maintenance lock.
    b.restore(legacy)
    require(b.verify_metadata(b.state()['database']) == (2, legacy_workspace),
            'Python и Go используют разную матрицу или реестр')

    # Construct a checksummed archive of a real database with a drifted ledger.
    bad_db = a.newdb()
    first = a.registry[0]
    a.sql(first[2], bad_db, transaction=True)
    workspace = a.verify(bad_db)
    a.sql("CREATE TABLE trace_migrations(version int,sha256 text); "
          "INSERT INTO trace_migrations VALUES (1,repeat('0',64));", bad_db)
    dump = root / 'drift.dump'
    with dump.open('xb') as stream:
        a.compose('exec', '-T', 'db', 'pg_dump', '-U', 'trace_app', '-d', bad_db,
                  '--format=custom', '--no-owner', '--no-acl', stdout=stream)
    corrupt = root / 'drift.tracebackup'
    pack(dump, corrupt, workspace)
    pointer = b.active.read_bytes()
    with core(binary, b, TRACE_TEST_SCHEMA='2') as client:
        fingerprint = client.request('backup.inspect', path=str(corrupt))['fingerprint']
        client.request('backup.restore', path=str(corrupt), fingerprint=fingerprint, confirmed=True,
                       error='INCOMPATIBLE_SCHEMA')
    require(b.active.read_bytes() == pointer, 'Checksum drift изменил активную базу')


def rotate(binary, cluster):
    folder, _ = index_files(cluster)
    manual = folder / 'Trace-Auto-20300101-000000Z-0000000000000000.tracebackup'
    manual.write_bytes(b'manual synthetic bytes')
    manual_outside = cluster.home / 'Backups' / 'manual.tracebackup'
    manual_outside.write_bytes(b'outside automatic')
    start = datetime.date(2032, 1, 1)
    for day in range(8):
        now = (start + datetime.timedelta(days=day)).isoformat() + 'T12:00:00Z'
        with core(binary, cluster, TRACE_TEST_SCHEMA='2', TRACE_TEST_NOW=now, TZ='UTC') as client:
            status = client.request('backup.auto')
            require(status['created'] and status['count'] <= 7, 'Автоматическая копия не создана или не ограничена')
            if day == 0:
                repeated = client.request('backup.auto')
                require(not repeated['created'] and repeated['count'] == status['count'],
                        'Второй запуск в тот же день создал копию')
    folder, records = index_files(cluster)
    paths = {record['name']: (folder / record['name']).stat().st_size for record in records}
    require(len(paths) == 7 and all(size > 0 for size in paths.values()), 'Не сохранено семь успешных копий')
    before = {file.name for file in folder.iterdir()}
    with core(binary, cluster, TRACE_TEST_SCHEMA='2', TRACE_TEST_NOW='2032-01-09T12:00:00Z',
              TRACE_TEST_AUTO_FAIL='1', TZ='UTC') as client:
        client.request('backup.auto', error='IO')
    require(before == {file.name for file in folder.iterdir()} and len(index_files(cluster)[1]) == 7,
            'Сбой последней копии удалил старые или оставил staging')
    with core(binary, cluster, TRACE_TEST_SCHEMA='2', TRACE_TEST_NOW='2032-01-09T12:00:00Z', TZ='UTC') as client:
        status = client.request('backup.auto')
        require(status['created'] and status['count'] == 7 and bool(status['lastSuccess']),
                'Успешный повтор после сбоя не записан')
    records = index_files(cluster)[1]
    latest = records[-1]
    original = folder / latest['name']
    original.unlink()
    original.write_bytes(b'manual replacement for the daily archive')
    previous = {record['name'] for record in records[:-1]}
    with core(binary, cluster, TRACE_TEST_SCHEMA='2', TRACE_TEST_NOW='2032-01-09T14:00:00Z', TZ='UTC') as client:
        status = client.request('backup.auto')
        require(status['created'] and status['count'] == 7, 'Потерянная копия за сегодня пропустила повтор')
    require(previous <= {record['name'] for record in index_files(cluster)[1]}
            and original.read_bytes() == b'manual replacement for the daily archive',
            'Ротация после потери архива удалила успешную или заменённую копию')
    require(manual.read_bytes() == b'manual synthetic bytes' and manual_outside.read_bytes() == b'outside automatic',
            'Ротация затронула ручные файлы')


def run():
    os.umask(0o077)
    endpoint = subprocess.check_output(
        ['docker', 'context', 'inspect', '--format', '{{(index .Endpoints "docker").Host}}'],
        text=True, timeout=8,
    ).strip()
    require(endpoint.startswith('unix:///') and
            (not os.getenv('DOCKER_HOST') or os.environ['DOCKER_HOST'].startswith('unix:///')),
            'Нужен локальный Unix-контекст Docker')
    with tempfile.TemporaryDirectory(prefix='trace-core-test-') as temp, contextlib.ExitStack() as stack:
        root = Path(temp)
        subprocess.run(['make', 'release'], cwd=ROOT, env=dict(os.environ, GOTELEMETRY='off'),
                       check=True, timeout=180)
        check_release(root)
        subprocess.run(['make', 'debug'], cwd=ROOT, env=dict(os.environ, GOTELEMETRY='off'),
                       check=True, timeout=180)
        debug = ROOT / 'build' / 'debug' / 'Trace Dev.app'
        check_build_symbols(debug, debug / 'Contents/Helpers/trace-core', development=True)
        binary = root / 'trace-core'
        subprocess.run(['go', 'build', '-mod=readonly', '-tags', 'tracedev,tracetest', '-ldflags',
                        '-X main.profile=test', '-o', binary, './cmd/trace-core'],
                       cwd=ROOT / 'backend', env=dict(os.environ, GOTELEMETRY='off'), timeout=180, check=True)
        a, b = Cluster('test', root / 'A'), Cluster('test', root / 'B', schema_target=2)
        require(a.port != b.port, 'Тестовые порты совпали')
        for cluster in (a, b):
            stack.callback(SUPPORT['dispose_and_check'], cluster)
            cluster.start()
        require(SUPPORT['inspect_storage'](a) != SUPPORT['inspect_storage'](b), 'Тесты разделяют том')
        check_demo(binary, a, root)
        import_legacy(binary, a, b, root)
        rotate(binary, b)
    print('PASS: debug-only tools, atomic migration, checksum drift, concurrent access, and rotation after failed export')


if __name__ == '__main__':
    run()
