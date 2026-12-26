#!/usr/bin/env python3
"""Manage portfolio risks, deadlines and meeting times on disposable PostgreSQL."""
import argparse
import contextlib
from datetime import datetime, timedelta, timezone
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
SUPPORT = runpy.run_path(str(ROOT / 'tests/acceptance/20.py'))
TRACE, LAYOUT = SUPPORT['TRACE'], SUPPORT['LAYOUT']
Cluster, core, require = SUPPORT['Cluster'], SUPPORT['core'], SUPPORT['require']
PRIVATE = 'TRACE-24-PRIVATE-SYNTHETIC'
PHASE = 'planning-tools'


def uid(index):
    return f'24000000-0000-4000-8000-{index:012d}'


def seed(client):
    day = datetime.now().replace(hour=9, minute=0, second=0, microsecond=0)

    def stamp(days=0, minutes=0):
        local = day + timedelta(days=days, minutes=minutes)
        return local.astimezone(timezone.utc).isoformat().replace('+00:00', 'Z')

    def add(index, kind, body, project=10, **fields):
        client.request('entries.create', id=uid(index), projectId=uid(project), kind=kind, body=body, **fields)

    client.request('people.create', id=uid(1), name='Анна Орлова')
    client.request('people.create', id=uid(2), name='Илья Ветров')
    client.request('projects.create', id=uid(10), title='Атлас', leadId=uid(1), jiraKey='ATL')
    client.request('projects.create', id=uid(11), title='Маяк')
    client.request('projects.create', id=uid(12), title='Линия', leadId=uid(2))
    client.request('projects.create', id=uid(13), title='Архив')
    client.request('projects.archive', id=uid(13))
    add(20, 'action', 'Проверить макеты', ownerId=uid(1), dueAt=stamp(-3), followUpAt=stamp(1))
    add(21, 'waiting', 'Получить смету', ownerId=uid(1), dueAt=stamp(-1))
    add(22, 'action', 'Подготовить демо', ownerId=uid(2), dueAt=stamp(2))
    add(23, 'action', 'Обновить план')
    add(24, 'action', 'Согласовать контракт', project=12, ownerId=uid(1), dueAt=stamp(4))
    add(25, 'action', 'Завершённая работа', ownerId=uid(1), dueAt=stamp(-2))
    client.request('entries.complete', id=uid(25), expectedRevision=1)
    add(26, 'action', PRIVATE, ownerId=uid(1), private=True, dueAt=stamp(-4))
    add(30, 'meeting', 'Планирование запуска', dueAt=stamp())
    add(31, 'meeting', 'Обсуждение макетов', dueAt=stamp(minutes=15))
    add(32, 'meeting', PRIVATE, private=True, dueAt=stamp(minutes=45))
    add(33, 'meeting', 'Черновик встречи')
    summary = client.request('projects.summary', id=uid(10))
    require((summary['openActions'], summary['openWaiting'], summary['overdue']) == (3, 1, 2),
            'Не совпали условия проверки портфеля')
    return [client.request('entries.get', id=uid(i)) for i in (20, 21, 22, 23, 24, 25, 30, 31, 33)]


def verify_records(client, before):
    for entry in before:
        after = client.request('entries.get', id=entry['id'])
        if entry['id'] != uid(20):
            require(after == entry, 'Изменена посторонняя запись')
            continue
        require(after['revision'] == entry['revision'] + 1 and after['doneAt'] is not None,
                'Завершение на доске не записано ровно один раз')
        require(all(after[key] == value for key, value in entry.items()
                    if key not in ('revision', 'doneAt', 'updatedAt')), 'Завершение изменило реквизиты')
    rows = client.request('entries.list', filters={'kind': 'meeting'}, limit=100)['items']
    require({row['id'] for row in rows} == {uid(30), uid(31), uid(33)}, 'Отмена создала встречу')


def run(args):
    os.umask(0o077)
    host = TRACE['local_docker']()
    if not args.built:
        subprocess.run(['bash', 'scripts/build.sh', 'smoke'], cwd=ROOT,
                       env=dict(os.environ, GOTELEMETRY='off'), check=True, timeout=240)
    app = ROOT / 'build/smoke/Trace Smoke.app'
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', app], check=True, timeout=20)
    binary = app / 'Contents/Helpers/trace-core'
    artifacts = args.artifacts.resolve()
    with tempfile.TemporaryDirectory(prefix='trace-core-test-') as temporary, contextlib.ExitStack() as stack:
        root = Path(temporary).resolve()
        cluster = Cluster('test', root / 'Planning tools')
        stack.callback(LAYOUT['dispose_and_check'], cluster)
        cluster.start()
        files = root / 'Fixture files'
        files.mkdir()
        with core(binary, cluster, forbidden_stderr=(PRIVATE.encode(),)) as client:
            before = seed(client)
        checks = TRACE['launch_smoke'](app, cluster, files, PHASE, host, artifacts)
        require(checks == dict(portfolio='risk+project', request='owner+selection+edit+copy',
                               board='wide+narrow+complete', filters='save+reset+apply+delete',
                               calendar='conflict+first-free+draft+cancel'), 'Проверены не все действия')
        target = artifacts / PHASE
        images = [LAYOUT['describe'](target / f'{name}.png')
                  for name in ('board-wide', 'board-compact', 'portfolio', 'request', 'availability')]
        require(images[0]['width'] > 1.4 * images[1]['width'], 'Не проверена адаптация доски')
        require(len({image['sha256'] for image in images}) == len(images), 'Снимки не различаются')
        require(PRIVATE.encode() not in (target / 'ui-result.json').read_bytes(), 'Утечка в отчёт')
        with core(binary, cluster, forbidden_stderr=(PRIVATE.encode(),)) as client:
            verify_records(client, before)
    print('PASS: portfolio risks, isolated status request, deadline board, saved filters, free time and cancellation')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--artifacts', type=Path, default=ROOT / 'build/qa/24/after')
    parser.add_argument('--built', action='store_true', help='Use an already signed smoke build')
    run(parser.parse_args())
