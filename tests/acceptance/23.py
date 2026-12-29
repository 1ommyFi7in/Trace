#!/usr/bin/env python3
"""Check projects.summary and signed workspace tools on disposable PostgreSQL."""
import argparse
import contextlib
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
SUPPORT = runpy.run_path(str(ROOT / 'tests/acceptance/20.py'))
TRACE, LAYOUT = SUPPORT['TRACE'], SUPPORT['LAYOUT']
Cluster, core, require = SUPPORT['Cluster'], SUPPORT['core'], SUPPORT['require']
import db

PRIVATE = 'TRACE-23-PRIVATE-SYNTHETIC'
NOW = '2035-01-15T12:00:00Z'
PAST = '2035-01-15T11:59:59Z'
FUTURE = '2035-01-16T12:00:00Z'


def uid(index):
    return f'23000000-0000-4000-8000-{index:012d}'


def create(client, project, index, kind, body, **fields):
    client.request('entries.create', id=uid(index), kind=kind, body=body, projectId=uid(project), **fields)


def summary(client, project, counts, items, meeting=None):
    result = client.request('projects.summary', id=uid(project))
    require(PRIVATE not in json.dumps(result, ensure_ascii=False), 'Личный текст в сводке')
    require(result == dict(projectId=uid(project), asOf=NOW, openActions=counts[0], openWaiting=counts[1],
                           overdue=counts[2], items=items, nextMeeting=meeting),
            'Неверные итоги, порядок, поля или момент расчёта сводки')
    return result


def item(index, title, *, due=None, follow=None, owner=None, name=None, kind='action'):
    return dict(id=uid(index), title=title, kind=kind, ownerId=uid(owner) if owner else None,
                ownerName=name, dueAt=due, followUpAt=follow)


def check_rpc(client):
    for params in ({}, dict(id=None), dict(id='bad'), dict(id=uid(1), private=True),
                   dict(id=uid(1), limit=1), dict(id=uid(1), asOf=NOW)):
        client.request('projects.summary', error='VALIDATION', **params)
    client.request('projects.summary', id=uid(999), error='NOT_FOUND')
    for index, title in ((1, 'Проверка выборки'), (2, 'Другой проект')):
        client.request('projects.create', id=uid(index), title=title)
    summary(client, 1, (0, 0, 0), [])
    for index, name in ((3, 'Лира'), (4, 'Лира'), (5, 'Я' * 170)):
        client.request('people.create', id=uid(index), name=name)
    # Same deadlines in different zones. Insert higher UUIDs first.
    create(client, 1, 11, 'waiting', 'Согласование', ownerId=uid(4), dueAt=PAST)
    create(client, 1, 10, 'action', 'Согласование', ownerId=uid(3), dueAt='2035-01-15T14:59:59+03:00')
    create(client, 1, 12, 'action', 'З' * 170, ownerId=uid(5), followUpAt='2030-01-01T00:00:00Z', dueAt=FUTURE)
    create(client, 1, 13, 'action', 'Граница', dueAt=NOW)
    create(client, 1, 14, 'waiting', 'Уточнение', ownerId=uid(3), followUpAt=FUTURE)
    create(client, 1, 15, 'action', 'Без срока')
    create(client, 1, 16, 'action', 'План', dueAt='2036-01-01T00:00:00Z')
    create(client, 1, 17, 'decision', 'Решение', dueAt=PAST)
    create(client, 1, 18, 'meeting', 'Без даты')
    create(client, 1, 19, 'meeting', 'Прошлая', dueAt=PAST)
    create(client, 1, 21, 'meeting', 'Вторая', dueAt=NOW)
    create(client, 1, 20, 'meeting', 'Первая', dueAt=NOW)
    create(client, 1, 22, 'meeting', 'Следующая', dueAt=FUTURE)
    for index, kind, due in ((23, 'action', '2020-01-01T00:00:00Z'), (24, 'meeting', NOW)):
        create(client, 1, index, kind, PRIVATE, private=True, dueAt=due)
        create(client, 2, index + 2, kind, 'Другой проект', dueAt=due)
        create(client, 1, index + 4, kind, 'Завершено', dueAt=due)
        client.request('entries.complete', id=uid(index + 4), expectedRevision=1)
    create(client, 1, 29, 'waiting', PRIVATE, private=True, ownerId=uid(3), dueAt=PAST)
    create(client, 1, 30, 'waiting', 'Завершено', ownerId=uid(3), dueAt=PAST)
    client.request('entries.complete', id=uid(30), expectedRevision=1)
    items = [
        item(10, 'Согласование', due=PAST, owner=3, name='Лира'),
        item(11, 'Согласование', due=PAST, owner=4, name='Лира', kind='waiting'),
        item(12, 'З' * 160, due=FUTURE, follow='2030-01-01T00:00:00Z', owner=5, name='Я' * 160),
        item(13, 'Граница', due=NOW),
        item(14, 'Уточнение', follow=FUTURE, owner=3, name='Лира', kind='waiting'),
    ]
    meeting = dict(id=uid(20), title='Первая', at=NOW)
    summary(client, 1, (5, 2, 2), items, meeting)
    for index in range(100, 205):
        create(client, 1, index, 'action', 'Проверка страницы')
    page = client.request('entries.list', filters={'projectId': uid(1)}, limit=100)
    require(page['nextCursor'] and all(row['id'] != uid(10) for row in page['items']),
            'Приоритетная запись должна быть за пределами первой страницы')
    summary(client, 1, (110, 2, 2), items, meeting)
    client.request('entries.complete', id=uid(20), expectedRevision=1)
    client.request('entries.update', id=uid(10), expectedRevision=1, patch={'private': True, 'body': PRIVATE})
    client.request('entries.update', id=uid(13), expectedRevision=1, patch={'projectId': uid(2)})
    client.request('entries.complete', id=uid(11), expectedRevision=1)
    client.request('people.archive', id=uid(3))
    client.request('projects.archive', id=uid(1))
    remaining = [items[2], items[4], item(16, 'План', due='2036-01-01T00:00:00Z'),
                 item(15, 'Без срока'), item(100, 'Проверка страницы')]
    return summary(client, 1, (108, 1, 0), remaining, dict(id=uid(21), title='Вторая', at=NOW))


def check_timeout(client, cluster, expected):
    with TRACE['hold_dump_lock'](db, cluster):
        start = time.monotonic()
        client.request('projects.summary', id=uid(1), error='DB_UNAVAILABLE')
        require(4 <= time.monotonic() - start < 10, 'Нарушен тайм-аут чтения сводки')
    require(client.request('projects.summary', id=uid(1)) == expected, 'Сводка не восстановилась после тайм-аута')


def seed_card(client, files):
    for index, name in ((301, 'Анна Орлова'), (302, 'Илья Ветров'), (303, 'Лена Соколова')):
        client.request('people.create', id=uid(index), name=name)
    client.request('projects.create', id=uid(310), title='Атлас')
    client.request('projects.create', id=uid(311), title='Маяк')
    today = datetime.now(timezone.utc).replace(hour=10, minute=30, second=0, microsecond=0)

    def day(offset):
        return (today + timedelta(days=offset)).isoformat().replace('+00:00', 'Z')

    dates = dict(due=day(-2), follow=day(2), meeting=day(1))
    (files / 'dates.json').write_text(json.dumps(dates))
    create(client, 310, 320, 'action', 'Проверить макеты', ownerId=uid(301), dueAt=dates['due'])
    create(client, 310, 321, 'waiting', 'Получить смету', ownerId=uid(302), dueAt=day(-1))
    create(client, 310, 322, 'action', 'Подготовить демо', ownerId=uid(303), dueAt=day(1))
    create(client, 310, 323, 'waiting', 'Согласовать тексты', ownerId=uid(301), followUpAt=dates['follow'])
    create(client, 310, 324, 'action', 'Обновить план')
    create(client, 310, 325, 'meeting', 'Обсудить запуск', participants=[uid(301), uid(302)], dueAt=dates['meeting'])
    create(client, 310, 326, 'action', PRIVATE, private=True, dueAt=day(-5))
    create(client, 310, 327, 'meeting', PRIVATE, private=True, dueAt=day(1))


def check_ui(app, cluster, host, files, artifacts):
    phase = 'project-summary'
    checks = TRACE['launch_smoke'](app, cluster, files, phase, host, artifacts)
    require(checks == dict(projects='atlas+empty+atlas', records='action+meeting', layout='wide-light+compact-dark'),
            'Неполная проверка карточки проекта')
    target = artifacts / phase
    wide, compact = (LAYOUT['describe'](target / f'summary-{layout}.png')
                     for layout in ('wide-light', 'compact-dark'))
    require(wide['width'] > compact['width'] * 1.4, 'Не проверены обе ширины окна')
    require(all(PRIVATE.encode() not in path.read_bytes() for path in target.glob('*.json')),
            'Личный текст в диагностике приложения')


def check_work_tools(app, cluster, host, files, artifacts):
    binary = app / 'Contents/Helpers/trace-core'
    today = datetime.now(timezone.utc).replace(second=0, microsecond=0)
    scheduled = today.isoformat().replace('+00:00', 'Z')
    with core(binary, cluster, forbidden_stderr=(PRIVATE.encode(),)) as client:
        create(client, 310, 328, 'decision', 'Согласовать сценарий')
        create(client, 310, 329, 'risk', 'Задержка поставки', ownerId=uid(301))
        create(client, 310, 330, 'meeting', 'Проверка релиза', dueAt=scheduled)
        create(client, 310, 331, 'meeting', 'Без даты')
        create(client, 310, 332, 'meeting', PRIVATE, dueAt=scheduled, private=True)
        create(client, 310, 333, 'action', 'Собрать отзывы', ownerId=uid(302))
        client.request('entries.complete', id=uid(333), expectedRevision=1)
        before = [client.request('entries.get', id=uid(index)) for index in (320, 321)]
    checks = TRACE['launch_smoke'](app, cluster, files, 'work-tools', host, artifacts)
    require(checks == dict(materials='blockers+report+agenda+edit+preview+meeting',
                           planner='week+undated+overdue+workload+move', template='append', calendar='day+month'),
            'Неполная проверка инструментов')
    agenda = (files / 'agenda.md').read_text(encoding='utf-8')
    require(agenda.startswith('# Повестка встречи · Атлас') and agenda.endswith('Сверить сроки') and
            'Проверить макеты' in agenda and 'Анна Орлова' in agenda and
            'Получить смету' not in agenda and PRIVATE not in agenda, 'Неверный текст экспорта Markdown')
    with core(binary, cluster, forbidden_stderr=(PRIVATE.encode(),)) as client:
        after = [client.request('entries.get', id=uid(index)) for index in (320, 321)]
        for original, current in zip(before, after):
            require(current['revision'] == original['revision'] + 1 and current['dueAt'] != original['dueAt'],
                    'Срок или ревизия поручения не изменились')
            require(all(current[key] == value for key, value in original.items()
                        if key not in ('revision', 'dueAt', 'updatedAt')), 'Перенос изменил другие поля')
        require(after[0]['dueAt'] == after[1]['dueAt'] and
                datetime.fromisoformat(after[0]['dueAt'].replace('Z', '+00:00')) > today,
                'Не назначен общий будущий срок')
        page = client.request('entries.list', filters={'projectId': uid(310)}, limit=100)
        require({row['id'] for row in page['items']} == {uid(i) for i in range(320, 334) if i not in (326, 327, 332)},
                'Созданы дубликаты при подготовке встречи')
        notes = client.request('entries.list', filters={'kind': 'inbox'}, limit=100)['items']
        require(any(row['body'].startswith('Тема встречи\n\n## Встреча 1:1') for row in notes),
                'Шаблон не добавлен в конец черновика')
    for period in ('day', 'month'):
        data = (files / f'{period}.ics').read_bytes()
        require(data.startswith(b'BEGIN:VCALENDAR\r\n') and data.endswith(b'END:VCALENDAR\r\n') and
                all(len(line) <= 75 for line in data.split(b'\r\n')), 'Некорректный iCalendar')
        content = data.decode().replace('\r\n ', '')
        require(f'UID:{uid(330)}@trace.local' in content and 'SUMMARY:Проверка релиза' in content and
                'DTSTART:' + today.strftime('%Y%m%dT%H%M%SZ') in content, 'Встреча отсутствует в экспорте')
        require(PRIVATE not in content and uid(331) not in content and uid(332) not in content,
                'В экспорт попала личная встреча или запись без даты')
    require(all(PRIVATE.encode() not in path.read_bytes() for path in (artifacts / 'work-tools').glob('*.json')),
            'Личный текст в диагностике приложения')


def run(args):
    os.umask(0o077)
    host = TRACE['local_docker']()
    if not args.built:
        subprocess.run(['bash', 'scripts/build.sh', 'smoke'], cwd=ROOT,
                       env=dict(os.environ, GOTELEMETRY='off'), check=True, timeout=210)
    app = ROOT / 'build/smoke/Trace Smoke.app'
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', app], check=True, timeout=20)
    binary = app / 'Contents/Helpers/trace-core'
    with tempfile.TemporaryDirectory(prefix='trace-core-test-') as temporary, contextlib.ExitStack() as stack:
        root = Path(temporary).resolve()
        cluster = Cluster('test', root / 'Project summary')
        stack.callback(LAYOUT['dispose_and_check'], cluster)
        cluster.start()
        files = root / 'Fixture files'
        files.mkdir()
        with core(binary, cluster, forbidden_stderr=(PRIVATE.encode(),), TRACE_TEST_NOW=NOW) as client:
            database = client.request('health')['database']
            expected = check_rpc(client)
            check_timeout(client, cluster, expected)
            health = client.request('health')
            require(health['database'] == database and health['schema'] == 3, 'Изменились база или схема')
            if not args.rpc_only:
                seed_card(client, files)
            path = client.request('backup.export', directory=str(files))['path']
            fingerprint = client.request('backup.inspect', path=path)['fingerprint']
            client.request('backup.restore', path=path, fingerprint=fingerprint, confirmed=True)
        with core(binary, cluster, forbidden_stderr=(PRIVATE.encode(),), TRACE_TEST_NOW=NOW) as client:
            require(client.request('projects.summary', id=uid(1)) == expected, 'Сводка изменилась после восстановления')
        print('PASS: projects.summary, validation, time, ties, pagination, privacy, mutations, timeout, archive and restore',
              flush=True)
        if not args.rpc_only:
            check_ui(app, cluster, host, files, args.artifacts.resolve())
            print('PASS: signed project card, project switching, original task and meeting, wide and compact layouts')
            check_work_tools(app, cluster, host, files, args.artifacts.resolve())
            print('PASS: project materials, planner batch move, template append and calendar export')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--artifacts', type=Path, default=ROOT / 'build/qa/23/after')
    parser.add_argument('--built', action='store_true', help='Use the already built signed smoke app')
    parser.add_argument('--rpc-only', action='store_true', help='Run only the helper and database checks')
    run(parser.parse_args())
