#!/usr/bin/env python3
"""Check local suggestions and quick capture with a signed app and disposable PostgreSQL."""
import argparse
import contextlib
from datetime import datetime
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
SUPPORT = runpy.run_path(str(ROOT / 'tests/acceptance/20.py'))
TRACE, LAYOUT = SUPPORT['TRACE'], SUPPORT['LAYOUT']
Cluster, core, require = SUPPORT['Cluster'], SUPPORT['core'], SUPPORT['require']
TASK = '**Задача** #Сол @Солотов 2028-06-10 в 10:30'
NOTE = '**Обычная запись**'
PRIVATE = 'TRACE-22-PRIVATE-SYNTHETIC'


def uid(index):
    return f'22000000-0000-4000-8000-{index:012d}'


def check_rpc(client):
    client.request('people.create', id=uid(1), name='Солотов')
    client.request('projects.create', id=uid(2), title='Сол')
    for index, name in enumerate(('Лира Одна', 'Лира Другая', 'Солотов'), 3):
        client.request('people.create', id=uid(index), name=name)
    client.request('people.archive', id=uid(5))
    client.request('entries.create', id=uid(6), kind='inbox', body=PRIVATE, private=True)
    before = client.request('entries.get', id=uid(6), private=True)
    client.request('entries.get', id=uid(6), error='NOT_FOUND')
    zone = 'Europe/Moscow'
    result = client.request('entries.parse', body=TASK + ' фича Поиск эпик Портал', timeZone=zone)
    require(result['kind'] == 'action' and result['people'] == [{'id': uid(1), 'name': 'Солотов'}]
            and result['project'] == {'id': uid(2), 'name': 'Сол'} and not result['warnings']
            and result['feature'] == 'Поиск' and result['epic'] == 'Портал'
            and result['dueAt'] == '2028-06-10T10:30:00+03:00',
            'Неверное распознавание справочника, меток или местного времени')
    ambiguous = client.request('entries.parse', body='Задача ответственный @Лира', timeZone=zone)
    require(not ambiguous['people'] and not ambiguous.get('owner') and ambiguous['warnings'],
            'Неоднозначное имя привязано к карточке или пропущено предупреждение')
    for params in (dict(body=' ', timeZone=zone), dict(body='я' * 8193, timeZone=zone),
                   dict(body='x\0', timeZone=zone), dict(body=TASK, timeZone='Invalid/Zone'),
                   dict(body=TASK, timeZone=zone, private=True)):
        client.request('entries.parse', error='VALIDATION', **params)
    require(not client.request('entries.list')['items']
            and client.request('entries.get', id=uid(6), private=True) == before
            and len(client.request('entries.list', filters={'private': True})['items']) == 1,
            'Разбор изменил записи или раскрыл приватный текст')


def check_saved(client, checks):
    require(checks.get('draft') == 'apply+clear+edit' and checks.get('saved') == 'inbox+action',
            'Не подтверждена работа подсказки в окне быстрого ввода')
    rows = client.request('entries.list')['items']
    require(len(rows) == 2 and {row['body'] for row in rows} == {TASK, NOTE},
            'Изменился Markdown или появились лишние записи')
    entries = {row['body']: client.request('entries.get', id=row['id']) for row in rows}
    require(all(entry['body'] == body and not entry['private'] and entry['revision'] == 1
                for body, entry in entries.items()), 'Неверная запись в PostgreSQL')
    note = entries[NOTE]
    require(note['kind'] == 'inbox' and not note['participants']
            and not any(note.get(key) for key in ('projectId', 'ownerId', 'dueAt')),
            'После изменения черновика сохранилась устаревшая подсказка')
    task = entries[TASK]
    expected = client.request('entries.parse', body=TASK, timeZone=checks['timeZone'])
    require(task['kind'] == 'action' and task['projectId'] == uid(2)
            and task['participants'] == [uid(1)] and not task.get('ownerId')
            and datetime.fromisoformat(task['dueAt']) == datetime.fromisoformat(expected['dueAt']),
            'Подтверждённые значения не сохранены')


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
        cluster = Cluster('test', root / 'Smart input')
        stack.callback(LAYOUT['dispose_and_check'], cluster)
        cluster.start()
        with core(binary, cluster, forbidden_stderr=(PRIVATE.encode(),)) as client:
            check_rpc(client)
        if not args.rpc_only:
            files = root / 'Fixture files'
            files.mkdir()
            checks = TRACE['launch_smoke'](app, cluster, files, 'smart-input', host, args.artifacts.resolve())
            with core(binary, cluster, forbidden_stderr=(PRIVATE.encode(),)) as client:
                check_saved(client, checks)
    print('PASS: entries.parse, ambiguity, privacy, validation and read-only behavior')
    if not args.rpc_only:
        print('PASS: signed quick capture, apply, clear, stale draft, Markdown and stored fields')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--artifacts', type=Path, default=ROOT / 'build/qa/22/after')
    parser.add_argument('--built', action='store_true', help='Use the already built signed smoke app')
    parser.add_argument('--rpc-only', action='store_true', help='Run only the helper and database checks')
    run(parser.parse_args())
