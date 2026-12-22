#!/usr/bin/env python3
"""Compare live Focus RPC, SwiftUI and PostgreSQL planner on synthetic data."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import runpy
import shutil
import signal
import subprocess
import tempfile
import time
import uuid

ROOT = Path(__file__).resolve().parents[2]
SUPPORT = runpy.run_path(str(ROOT / 'tests' / 'acceptance' / '04.py'))
UI = runpy.run_path(str(ROOT / 'tests' / 'acceptance' / '03.py'))
Cluster, core, require = SUPPORT['Cluster'], SUPPORT['core'], SUPPORT['require']
NOW = '2026-03-08T05:00:00Z'
NY = 'America/New_York'
GROUPS = ('overdue', 'today', 'followUp', 'undated')


def id_for(n):
    return str(uuid.UUID(int=n))


PROJECT, OTHER_PROJECT = id_for(201), id_for(202)
OWNER, OTHER_OWNER = id_for(211), id_for(212)


def ids(page):
    return {group: [entry['id'] for entry in page[group]] for group in GROUPS}


def expected(overdue=(), today=(), follow=(), undated=()):
    return {group: [id_for(n) for n in values] for group, values in zip(GROUPS, (overdue, today, follow, undated))}


def flattened(groups):
    return [value for group in GROUPS for value in groups[group]]


def seed(client):
    for id, title in ((PROJECT, 'Проект Focus'), (OTHER_PROJECT, 'Другой проект')):
        client.request('projects.create', id=id, title=title)
    for id, name in ((OWNER, 'Ответственный'), (OTHER_OWNER, 'Другой ответственный')):
        client.request('people.create', id=id, name=name)

    entries = [
        (1, {'dueAt': '2026-03-08T04:59:59.999999Z', 'participants': [OTHER_OWNER]}),
        (2, {'dueAt': NOW, 'followUpAt': '2026-03-08T04:00:00Z'}),
        (3, {'dueAt': '2026-03-09T03:59:59.999999Z'}),
        (4, {'dueAt': '2026-03-09T04:00:00Z'}),
        (5, {'kind': 'waiting', 'followUpAt': '2026-03-08T04:30:00Z'}),
        (6, {'kind': 'waiting'}),
        (7, {'dueAt': '2026-03-08T02:00:00Z', 'private': True}),
        (8, {'dueAt': '2026-03-08T02:00:00Z'}),
        (9, {'kind': 'decision', 'dueAt': NOW}),
        (10, {'dueAt': '2026-03-10T12:00:00Z', 'followUpAt': '2026-03-08T03:00:00Z'}),
        (11, {'followUpAt': '2026-03-09T07:00:00Z'}),
        (12, {'dueAt': NOW}),
        (13, {'dueAt': '2026-03-08T03:00:00Z', 'ownerId': OTHER_OWNER}),
        (14, {'dueAt': '2026-03-08T02:00:00Z', 'projectId': OTHER_PROJECT}),
        (15, {'kind': 'waiting', 'followUpAt': NOW}),
    ]
    for index, fields in entries:
        params = dict(id=id_for(index), body=f'Синтетический пример {index}', kind='action',
                      ownerId=OWNER, projectId=PROJECT)
        params.update(fields)
        client.request('entries.create', **params)
    client.request('entries.complete', id=id_for(8), expectedRevision=1)


def clock(cluster, value):
    (cluster.home / '.focus-clock').write_text(value + '\n')


def assert_semantics(client, cluster):
    cases = expected(overdue=(14, 13, 1), today=(2, 12, 3), follow=(10, 5, 15), undated=(6,))
    page = client.request('focus.list', timeZone=NY)
    require(ids(page) == cases and page['nextCursor'] is None, 'Группы на 23-часовом дне вычислены неверно')
    require(len(flattened(cases)) == len(set(flattened(cases))), 'Запись попала в две группы')
    tokyo = client.request('focus.list', timeZone='Asia/Tokyo')
    require(ids(tokyo) == expected(overdue=(14, 13, 1), today=(2, 12), follow=(10, 5, 15), undated=(6,)),
            'Вторая зона использовала границу первой')
    require(ids(client.request('focus.list', timeZone=NY, filters={'ownerId': OTHER_OWNER})) ==
            expected(overdue=(13,)), 'Участник попал в фильтр ответственного')
    require(ids(client.request('focus.list', timeZone=NY, filters={'projectId': OTHER_PROJECT})) ==
            expected(overdue=(14,)), 'Фильтр проекта включил чужие записи')
    client.request('focus.list', timeZone='Local', error='VALIDATION')
    client.request('focus.list', timeZone=NY, filters={'private': True}, error='VALIDATION')

    first = client.request('focus.list', timeZone=NY, limit=2)
    require(first['nextCursor'], 'Нужен курсор продолжения')
    clock(cluster, '2026-03-09T06:00:00Z')
    require(ids(client.request('focus.list', timeZone=NY)) != cases, 'Тестовые часы не изменили группы')
    client.request('focus.list', timeZone='UTC', cursor=first['nextCursor'], error='VALIDATION')
    client.request('focus.list', timeZone=NY, filters={'ownerId': OWNER}, cursor=first['nextCursor'], error='VALIDATION')
    joined = ids(first)
    cursor = first['nextCursor']
    for _ in range(12):
        if not cursor:
            break
        page = client.request('focus.list', timeZone=NY, limit=2, cursor=cursor)
        for group, values in ids(page).items():
            joined[group].extend(values)
        cursor = page['nextCursor']
    require(cursor is None and joined == cases, 'Переход через полночь разрушил общую выборку')
    clock(cluster, NOW)

    before = client.request('entries.get', id=id_for(10))
    edited = client.request('entries.update', id=id_for(10), expectedRevision=before['revision'],
                            patch={'followUpAt': '2026-03-09T07:00:00Z'})
    require(edited['dueAt'] == before['dueAt'], 'Перенос повторного контакта сдвинул срок')
    scheduled = ids(client.request('focus.list', timeZone=NY))
    require(id_for(10) not in flattened(scheduled), 'Перенос контакта не убрал просроченное напоминание')
    client.request('entries.update', id=id_for(10), expectedRevision=edited['revision'],
                   patch={'followUpAt': before['followUpAt']})
    done = client.request('entries.complete', id=id_for(2), expectedRevision=1)
    require(id_for(2) not in flattened(ids(client.request('focus.list', timeZone=NY))),
            'Закрытая запись осталась в Focus')
    client.request('entries.reopen', id=id_for(2), expectedRevision=done['revision'])
    require(ids(client.request('focus.list', timeZone=NY)) == cases, 'Запись не вернулась без перезапуска')

    # The old ZoneBounds implementation could loop infinitely after a non-advancing POSIX boundary.
    clock(cluster, '2040-12-31T12:00:00Z')
    for n, due in ((31, '2041-01-01T04:59:59.999999Z'), (32, '2041-01-01T05:00:00Z')):
        client.request('entries.create', id=id_for(n), kind='action', body='Регрессия конца года', dueAt=due)
    client.send(id='year-end', method='focus.list', params={'timeZone': NY})
    response = client.read(timeout=5)
    require(response.get('id') == 'year-end' and response.get('ok') is True and
            ids(response['result'])['today'] == [id_for(31)] and
            id_for(32) not in flattened(ids(response['result'])), 'Неверная граница 2041-01-01T05:00:00Z')
    clock(cluster, NOW)
    return cases


def assert_ui(binary, cluster, expected_groups, artifacts):
    with tempfile.TemporaryDirectory(prefix='trace-ui-test-') as tmp:
        fixture = Path(tmp)
        app = fixture / 'Focus copy with spaces' / 'Trace Dev.app'
        app.parent.mkdir()
        shutil.copytree(ROOT / 'build' / 'debug' / 'Trace Dev.app', app, symlinks=True)
        helper = app / 'Contents' / 'Helpers' / 'trace-core'
        shutil.copy2(binary, helper)
        subprocess.run(['codesign', '--force', '--sign', '-', helper], check=True, timeout=15)
        subprocess.run(['codesign', '--force', '--sign', '-', app], check=True, timeout=15)
        subprocess.run(['codesign', '--verify', '--deep', '--strict', app], check=True, timeout=15)
        (fixture / '.trace-ui-test').write_text('Trace UI test\n')
        (fixture / 'focus-fixture.json').write_text(json.dumps({
            'home': str(cluster.home), 'port': cluster.port, 'project': cluster.project,
            'now': NOW, 'zone': NY, 'entry': id_for(2),
        }))
        try:
            subprocess.run(['open', '-n', '-W', '-a', app, '--args', '--ui-test', fixture,
                            '--auto-check', '--focus-check'], check=True, timeout=36)
        except subprocess.TimeoutExpired:
            pid_file = fixture / 'ui-pid'
            if pid_file.is_file():
                os.kill(int(pid_file.read_text()), signal.SIGTERM)
            raise
        report = json.loads((fixture / 'ui-result.json').read_text())
        require(report.get('ok') is True, f"UI Focus не прошёл этап {report.get('check', 'unknown')}")
        require(report.get('profile') == 'test' and report.get('groups') == expected_groups,
                'Группы Focus в живой Swift-модели расходятся с RPC')
        require(all(report.get(key) is True for key in ('entry', 'project', 'owner')), 'Focus не открыл связанные карточки')
        require(UI['child_exited'](int((fixture / 'ui-pid').read_text())) and UI['child_exited'](report['helperPID']),
                'Тестовое приложение или его helper не завершились')
        UI['check_png'](fixture / 'focus.png')
        if artifacts:
            shutil.copyfile(fixture / 'focus.png', artifacts / 'focus.png')
            (artifacts / 'ui-counts.json').write_text(json.dumps({group: len(values) for group, values in report['groups'].items()}))


def measure(client, cluster, artifacts):
    database = cluster.state()['database']
    cluster.sql(f"""
        TRUNCATE public.entries CASCADE;
        INSERT INTO public.entries(kind,body,project_id,owner_id,private,due_at,follow_up_at,done_at)
        SELECT CASE WHEN g % 2 = 0 THEN 'action' ELSE 'waiting' END, 'Запись синтетической нагрузки',
               '{PROJECT}'::uuid, '{OWNER}'::uuid, g % 11 = 0,
               CASE g % 5 WHEN 0 THEN '{NOW}'::timestamptz - make_interval(secs => g)
                          WHEN 1 THEN '{NOW}'::timestamptz + interval '2 hours'
                          WHEN 2 THEN '{NOW}'::timestamptz + interval '3 days' END,
               CASE g % 5 WHEN 2 THEN '{NOW}'::timestamptz - interval '12 hours'
                          WHEN 4 THEN '{NOW}'::timestamptz + interval '3 days' END,
               CASE WHEN g % 17 = 0 THEN '{NOW}'::timestamptz END
        FROM generate_series(1,10000) AS g;
        ANALYZE public.entries;
        ANALYZE public.participants;
        """, database)
    require(cluster.sql('SELECT count(*) FROM public.entries;', database) == '10000', 'Нагрузка не содержит 10 000 строк')
    started = time.perf_counter()
    page = client.request('focus.list', timeZone=NY)
    rpc_ms = (time.perf_counter() - started) * 1000
    require(len(flattened(ids(page))) == 50 and page['nextCursor'], 'Первая страница нагрузки ограничена неверно')
    plan = client.request('focus.explain', timeZone=NY)
    summary = plan[0]
    require('Actual Rows' in summary['Plan'] and summary['Plan']['Actual Rows'] == 51,
            'Нужен план реально выполненного запроса с запасной строкой для cursor')
    measured = {'rows': 10000, 'limit': 50, 'rpcMs': round(rpc_ms, 3),
                'planningMs': summary['Planning Time'], 'executionMs': summary['Execution Time']}
    if artifacts:
        (artifacts / 'focus-plan.json').write_text(json.dumps(plan, indent=2) + '\n')
        (artifacts / 'timings.json').write_text(json.dumps(measured, indent=2) + '\n')
    print('Focus 10000:', json.dumps(measured, sort_keys=True))


def run(artifacts):
    os.umask(0o077)
    endpoint = subprocess.check_output(
        ['docker', 'context', 'inspect', '--format', '{{(index .Endpoints "docker").Host}}'],
        text=True, timeout=8,
    ).strip()
    require(endpoint.startswith('unix:///') and
            (not os.getenv('DOCKER_HOST') or os.environ['DOCKER_HOST'].startswith('unix:///')),
            'Нужен локальный Unix-контекст Docker')
    if artifacts:
        artifacts.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='trace-core-test-') as tmp, contextlib.ExitStack() as stack:
        root = Path(tmp)
        binary = root / 'trace-core'
        subprocess.run(['go', 'build', '-mod=readonly', '-tags', 'tracetest', '-ldflags',
                        '-X main.profile=test', '-o', binary, './cmd/trace-core'],
                       cwd=ROOT / 'backend', env=dict(os.environ, GOTELEMETRY='off'), check=True, timeout=180)
        cluster = Cluster('test', root / 'Focus')
        require(cluster.port not in (55432, 55433), 'Конфликт постоянного порта')
        stack.callback(SUPPORT['dispose_and_check'], cluster)
        cluster.start()
        clock(cluster, NOW)
        with core(binary, cluster, TRACE_TEST_CLOCK_FILE='1') as client:
            seed(client)
            groups = assert_semantics(client, cluster)
            assert_ui(binary, cluster, groups, artifacts)
            measure(client, cluster, artifacts)
    print('PASS: Focus boundaries, priorities, scopes, anchored cursor, transitions, real SwiftUI, and 10 000-row plan')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--artifacts', type=Path)
    run(parser.parse_args().artifacts)
