#!/usr/bin/env python3
"""Exercise compile-time dev tools, real migrations and retention on local synthetic profiles."""
import argparse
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
from db import TABLES, atomic, pack, storage_migrations, unpack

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
               TRACE_TEST_SCHEMA='4', TRACE_TEST_MIGRATION_FAIL='1', TRACE_TEST_AUTO_FAIL='1')
    frames = b''.join(json.dumps(dict(v=1, id=method, method=method, params={})).encode() + b'\n'
                      for method in ('hello', 'dev.seed', 'dev.clearDemo', 'dev.fault', 'dev.diagnostics',
                                     'focus.explain', 'entries.unknown'))
    process = subprocess.run([helper], input=frames, capture_output=True, env=env, timeout=8, check=True)
    responses = [json.loads(line) for line in process.stdout.splitlines()]
    require(len(responses) == 7 and responses[0]['result']['profile'] == 'prod'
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
        require(diagnostics['profile'] == 'test' and diagnostics['schema'] == 3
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


def check_upgraded_rows(cluster, before):
    # Compare every original value, including private bodies and attachments,
    # after adding the schema 3 defaults to each legacy row.
    def canonical_row(row):
        return json.dumps(row, sort_keys=True)

    expected = dict(zip(TABLES, map(json.loads, before)))
    expected['trace_meta'][0]['schema_version'] = 3
    for person in expected['people']:
        person['team'] = ''
    for entry in expected['entries']:
        entry.update(duration_minutes=None, meeting_type=None)
    actual = dict(zip(TABLES, map(json.loads, SUPPORT['rows'](cluster))))
    for table in TABLES:
        require(sorted(actual[table], key=canonical_row) == sorted(expected[table], key=canonical_row),
                f'Изменились данные таблицы {table} после миграции')


def upgrade_active(binary, cluster, root):
    # Build an original workspace with the v1 ledger, before installing the
    # search extension. Exercise the same startup path as the bundled ImportKit.
    original = cluster.newdb()
    version, checksum, sql = cluster.registry[0]
    cluster.sql(sql + storage_migrations.CREATE_LEDGER + storage_migrations.record(version, checksum),
                original, transaction=True)
    cluster.sql((ROOT / 'tests/fixture.sql').read_text(), original, transaction=True)
    cluster.sql("INSERT INTO public.entries(body,private) VALUES ('Тестовая запись', false), "
                "('Личная запись', true); INSERT INTO public.people(name, archived_at) "
                "VALUES ('Архив', now());", original, transaction=True)
    workspace = cluster.verify(original)
    before = SUPPORT['rows'](cluster, original)
    atomic(cluster.active, json.dumps(dict(database=original, history=[cluster.state()['database']])))
    pointer = cluster.active.read_bytes()
    with core(binary, cluster) as client:
        health = client.request('health')
        require(not health['connected'] and health['error']['code'] == 'DB_UPGRADE_REQUIRED',
                'Ядро не предложило обновить старую базу')
        client.request('entries.list', error='INCOMPATIBLE_SCHEMA')
        (root / 'v1').mkdir()
        legacy = client.request('backup.export', directory=str(root / 'v1'))
        require(legacy['manifest']['schema'] == 1, 'Неверная версия в экспорте v1')
        try:
            cluster.up()
        except BlockingIOError:
            pass
        else:
            raise AssertionError('Обновление при занятой блокировке')
    require(cluster.active.read_bytes() == pointer, 'Изменился указатель во время блокировки')
    cluster.migration_fail = True
    try:
        cluster.up()
    except subprocess.CalledProcessError:
        pass
    else:
        raise AssertionError('Ошибка шага миграции проигнорирована')
    finally:
        cluster.migration_fail = False
    require(cluster.active.read_bytes() == pointer and SUPPORT['rows'](cluster) == before,
            'Ошибка миграции затронула исходную базу')
    cluster.up()
    current = cluster.state()['database']
    require(cluster.verify_metadata(current) == (3, workspace) and cluster.state()['history'][0] == original,
            'db-up не сохранил пространство или исходную базу')
    check_upgraded_rows(cluster, before)
    require(SUPPORT['rows'](cluster, original) == before, 'Данные исходной базы изменились при обновлении')
    folder, files = index_files(cluster)
    require(len(files) == 2, 'Ожидалась одна копия на каждую попытку обновления')
    for i, record in enumerate(files):
        manifest = unpack(folder / record['name'], root / f'v1-{i}.dump')
        require((manifest['schema'], manifest['workspace']) == (1, workspace), 'Копия не соответствует v1')
    cluster.up()
    require(cluster.state()['database'] == current and index_files(cluster)[1] == files,
            'Повторный запуск создал новую миграцию')
    with core(binary, cluster) as client:
        require(client.request('health')['schema'] == 3, 'Ядро не приняло обновлённую схему')
        client.request('backup.rollback', database=original, confirmed=True)
        require(client.request('health')['error']['code'] == 'DB_UPGRADE_REQUIRED',
                'Откат на v1 не требует повторного обновления')
        approved = client.request('backup.inspect', path=legacy['path'])['fingerprint']
        client.request('backup.restore', path=legacy['path'], fingerprint=approved, confirmed=True)
        require(client.request('health')['schema'] == 3, 'Go не обновил восстановленную схему v1')
        check_upgraded_rows(cluster, before)


def upgrade_v2(cluster, root):
    """Build a real schema 2 with the original GIN indexes and no schema 3 columns."""
    original = cluster.newdb()
    first, second = cluster.registry[:2]
    cluster.sql(first[2] + storage_migrations.CREATE_LEDGER + storage_migrations.record(*first[:2])
                + second[2] + storage_migrations.record(*second[:2])
                + 'UPDATE public.trace_meta SET schema_version=2;', original, transaction=True)
    cluster.sql((ROOT / 'tests/fixture.sql').read_text() + """
        INSERT INTO public.entries(kind,body,private) VALUES
          ('meeting','Проверка синтетического маршрута',false),
          ('feedback','Личная запись',true);
    """, original, transaction=True)
    schema, workspace = cluster.verify_metadata(original)
    require(schema == 2, 'Ожидалась исходная схема 2')
    before = SUPPORT['rows'](cluster, original)
    atomic(cluster.active, json.dumps(dict(database=original, history=[cluster.state()['database']])))
    legacy = cluster.export(root / 'v2')
    cluster.up()
    current = cluster.state()['database']
    require(current != original and cluster.state()['history'][0] == original
            and cluster.verify_metadata(current) == (3, workspace)
            and cluster.verify_metadata(original) == (2, workspace),
            'Переход 2→3 потерял исходную базу или пространство')
    require(SUPPORT['rows'](cluster, original) == before, 'Миграция 2→3 изменила исходную базу')
    check_upgraded_rows(cluster, before)
    # Both versions must have all nine original, usable GIN indexes. Force
    # the planner to use the original expression for this tiny fixture.
    for database in (original, current):
        plan = cluster.sql("""
            SET enable_seqscan=off;
            EXPLAIN (ANALYZE, FORMAT JSON)
            SELECT body FROM public.entries WHERE NOT private AND
              to_tsvector('pg_catalog.russian'::regconfig,
                lower(left(CASE WHEN NOT private THEN body END, 65536) COLLATE pg_catalog.pg_c_utf8))
              @@ plainto_tsquery('pg_catalog.russian'::regconfig,'маршрут');
        """, database)
        require('"Index Name": "entries_search_russian"' in plan
                and json.loads(plan)[0]['Plan']['Actual Rows'] == 1,
                'Индекс GIN не используется или изменились результаты поиска')
    cluster.sql("""
        UPDATE public.entries SET duration_minutes=10080, meeting_type='planning' WHERE kind='meeting';
        UPDATE public.people SET team=repeat('Я',160);
    """, current, transaction=True)
    for statement, error in (
        ('UPDATE public.entries SET duration_minutes=0', b'entries_duration_minutes_check'),
        ('UPDATE public.entries SET duration_minutes=10081', b'entries_duration_minutes_check'),
        ("UPDATE public.entries SET meeting_type='unsupported'", b'entries_meeting_type_check'),
        ("UPDATE public.people SET team=repeat('Я',161)", b'people_team_check'),
        ('UPDATE public.people SET team=NULL', b'"team"'),
    ):
        try:
            cluster.sql(statement, current, stderr=subprocess.PIPE)
        except subprocess.CalledProcessError as exc:
            require(error in exc.stderr, 'Отказ не связан с ограничением поля схемы 3')
        else:
            raise AssertionError('База приняла недопустимое значение поля схемы 3')
    return legacy, before


def damaged_v3(cluster, root):
    """A valid archive digest and ledger cannot hide a missing column or a weaker CHECK."""
    database = cluster.state()['database']
    workspace = cluster.verify(database)
    pointer = cluster.active.read_bytes()
    before = SUPPORT['rows'](cluster)
    damaged = cluster.newdb()
    cluster.sql(cluster.registry[0][2], damaged, transaction=True)
    storage_migrations.migrate_candidate(cluster, damaged, 1)
    damaged_workspace = cluster.verify(damaged)

    def snapshot(stem):
        dump = root / (stem + '.dump')
        with dump.open('xb') as stream:
            cluster.compose('exec', '-T', 'db', 'pg_dump', '-U', 'trace_app', '-d', damaged,
                            '--format=custom', '--no-owner', '--no-acl', stdout=stream)
        archive = root / (stem + '.tracebackup')
        pack(dump, archive, damaged_workspace)
        return archive

    # A same-named constraint or default may have changed without a ledger update.
    archives = []
    for damage, repair in (
        ("ALTER TABLE people ALTER team SET DEFAULT 'Other'", "ALTER TABLE people ALTER team SET DEFAULT ''"),
        ("ALTER TABLE entries DROP CONSTRAINT entries_duration_minutes_check, "
         "ADD CONSTRAINT entries_duration_minutes_check CHECK (duration_minutes BETWEEN 0 AND 10080)",
         "ALTER TABLE entries DROP CONSTRAINT entries_duration_minutes_check, "
         "ADD CONSTRAINT entries_duration_minutes_check CHECK (duration_minutes BETWEEN 1 AND 10080)"),
    ):
        cluster.sql(damage, damaged)
        try:
            cluster.verify(damaged)
        except ValueError as exc:
            require('Неполная схема рабочих данных' in str(exc), 'Неожиданная причина отказа')
        else:
            raise AssertionError('База принята с изменённым ограничением или значением по умолчанию')
        archives.append(snapshot('changed-metadata-' + str(len(archives))))
        cluster.sql(repair, damaged)
        require(cluster.verify(damaged) == damaged_workspace, 'Схема после восстановления отклонена')
    cluster.sql('ALTER TABLE public.entries DROP COLUMN meeting_type;', damaged)
    archive = snapshot('missing-meeting-type')
    try:
        cluster.restore(archive)
    except ValueError as exc:
        require('Неполная схема рабочих данных' in str(exc), 'Отказ не связан с отсутствующим столбцом')
    else:
        raise AssertionError('Python принял архив без поля meeting_type')
    require(cluster.active.read_bytes() == pointer and cluster.verify(database) == workspace
            and SUPPORT['rows'](cluster) == before, 'Повреждённый архив изменил активные данные')
    return archives + [archive]


def check_v2_restore(binary, cluster, root):
    legacy, before = upgrade_v2(cluster, root)
    damaged = damaged_v3(cluster, root)
    pointer = cluster.active.read_bytes()
    with core(binary, cluster) as client:
        for archive in damaged:
            approval = client.request('backup.inspect', path=str(archive))
            client.request('backup.restore', path=str(archive), fingerprint=approval['fingerprint'],
                           confirmed=True, error='INCOMPATIBLE_SCHEMA')
            require(cluster.active.read_bytes() == pointer, 'Go переключил базу на повреждённую схему')
        approval = client.request('backup.inspect', path=str(legacy))
        require(approval['manifest']['schema'] == 2, 'Неверно распознан архив v2')
        client.request('backup.restore', path=str(legacy), fingerprint=approval['fingerprint'], confirmed=True)
        require(client.request('health')['schema'] == 3, 'Go не обновил схему 2 при импорте')
        check_upgraded_rows(cluster, before)


def import_legacy(binary, a, b, root):
    source = a.newdb()
    a.sql(a.registry[0][2], source, transaction=True)
    legacy_workspace = a.verify(source)
    dump = root / 'legacy.dump'
    with dump.open('xb') as stream:
        a.compose('exec', '-T', 'db', 'pg_dump', '-U', 'trace_app', '-d', source,
                  '--format=custom', '--no-owner', '--no-acl', stdout=stream)
    legacy = root / 'legacy.tracebackup'
    pack(dump, legacy, legacy_workspace, schema=1)
    current = b.state()['database']
    old_workspace = b.verify(current)
    pointer = b.active.read_bytes()
    before = set(b.databases())
    with core(binary, b, TRACE_TEST_SCHEMA='4', TRACE_TEST_MIGRATION_FAIL='1') as client:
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
    require(b.sql("SELECT schema_version,to_regclass('public.trace_test_v4'),to_regclass('public.trace_migrations'),"
                  "to_regclass('public.entries_search_literal') FROM public.trace_meta;", rolled) == '1|||',
            'Кандидат сохранил частичную миграцию')
    folder, numbered = index_files(b)
    require(len(numbered) == 1, 'Не опубликована автоматическая копия перед миграцией')
    saved = folder / numbered[0]['name']
    metadata = unpack(saved, root / 'old.dump', max_schema=4)
    require(metadata['schema'] == 4 and metadata['workspace'] == old_workspace,
            'Предмиграционная копия не сохраняет исходную базу')

    with core(binary, b, TRACE_TEST_SCHEMA='4') as client:
        with core(binary, b, TRACE_TEST_SCHEMA='4') as competing:
            require(competing.request('health')['connected'], 'Вторая копия не получила shared lock')
            client.request('backup.restore', path=str(legacy), confirmed=True, fingerprint=approved, error='BUSY')
        restored = client.request('backup.restore', path=str(legacy), confirmed=True, fingerprint=approved)
        health = client.request('health')
        require(health['workspace'] == restored['workspace'] == legacy_workspace and health['schema'] == 4
                and restored['database'] != current and health['history'] == [current],
                'Миграция не переключила подтверждённого кандидата')
        candidate = restored['database']
        require(b.sql('SELECT marker FROM public.trace_test_v4;', candidate) == 'synthetic migration v4'
                and b.sql('SELECT count(*) FROM public.trace_migrations;', candidate) == '4',
                'Миграция не записала тестовую таблицу и журнал')

    exported = b.export(root / 'V4')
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
    require(b.verify_metadata(b.state()['database']) == (4, legacy_workspace),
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
    pack(dump, corrupt, workspace, schema=1)
    pointer = b.active.read_bytes()
    with core(binary, b, TRACE_TEST_SCHEMA='4') as client:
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
        with core(binary, cluster, TRACE_TEST_SCHEMA='4', TRACE_TEST_NOW=now, TZ='UTC') as client:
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
    with core(binary, cluster, TRACE_TEST_SCHEMA='4', TRACE_TEST_NOW='2032-01-09T12:00:00Z',
              TRACE_TEST_AUTO_FAIL='1', TZ='UTC') as client:
        client.request('backup.auto', error='IO')
    require(before == {file.name for file in folder.iterdir()} and len(index_files(cluster)[1]) == 7,
            'Сбой последней копии удалил старые или оставил staging')
    with core(binary, cluster, TRACE_TEST_SCHEMA='4', TRACE_TEST_NOW='2032-01-09T12:00:00Z', TZ='UTC') as client:
        status = client.request('backup.auto')
        require(status['created'] and status['count'] == 7 and bool(status['lastSuccess']),
                'Успешный повтор после сбоя не записан')
    records = index_files(cluster)[1]
    latest = records[-1]
    original = folder / latest['name']
    original.unlink()
    original.write_bytes(b'manual replacement for the daily archive')
    previous = {record['name'] for record in records[:-1]}
    with core(binary, cluster, TRACE_TEST_SCHEMA='4', TRACE_TEST_NOW='2032-01-09T14:00:00Z', TZ='UTC') as client:
        status = client.request('backup.auto')
        require(status['created'] and status['count'] == 7, 'Потерянная копия за сегодня пропустила повтор')
    require(previous <= {record['name'] for record in index_files(cluster)[1]}
            and original.read_bytes() == b'manual replacement for the daily archive',
            'Ротация после потери архива удалила успешную или заменённую копию')
    require(manual.read_bytes() == b'manual synthetic bytes' and manual_outside.read_bytes() == b'outside automatic',
            'Ротация затронула ручные файлы')


def run(*, built=False):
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
        if not built:
            subprocess.run(['task', 'release'], cwd=ROOT, env=dict(os.environ, GOTELEMETRY='off'),
                           check=True, timeout=180)
        check_release(root)
        if not built:
            subprocess.run(['task', 'debug'], cwd=ROOT, env=dict(os.environ, GOTELEMETRY='off'),
                           check=True, timeout=180)
        debug = ROOT / 'build' / 'debug' / 'Trace Dev.app'
        check_build_symbols(debug, debug / 'Contents/Helpers/trace-core', development=True)
        binary = root / 'trace-core'
        subprocess.run(['go', 'build', '-mod=readonly', '-tags', 'tracedev,tracetest', '-ldflags',
                        '-X main.profile=test', '-o', binary, './cmd/trace-core'],
                       cwd=ROOT / 'backend', env=dict(os.environ, GOTELEMETRY='off'), timeout=180, check=True)
        a, b = Cluster('test', root / 'A'), Cluster('test', root / 'B', schema_target=4)
        require(a.port != b.port, 'Тестовые порты совпали')
        for cluster in (a, b):
            stack.callback(SUPPORT['dispose_and_check'], cluster)
            cluster.start()
        require(SUPPORT['inspect_storage'](a) != SUPPORT['inspect_storage'](b), 'Тесты разделяют том')
        check_demo(binary, a, root)
        upgrade_active(binary, a, root)
        check_v2_restore(binary, a, root)
        import_legacy(binary, a, b, root)
        rotate(binary, b)
    print('PASS: debug-only tools, atomic migration, checksum drift, concurrent access, and rotation after failed export')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--built', action='store_true', help='Use the debug and release apps built by the release check')
    run(built=parser.parse_args().built)
