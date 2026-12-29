#!/usr/bin/env python3
"""Verify daily navigation and planning in a signed window on disposable PostgreSQL."""
import argparse
import contextlib
from datetime import datetime
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
SUPPORT = runpy.run_path(str(ROOT / 'tests/acceptance/24.py'))
TRACE, LAYOUT = SUPPORT['TRACE'], SUPPORT['LAYOUT']
Cluster, core, require = SUPPORT['Cluster'], SUPPORT['core'], SUPPORT['require']
seed, uid, PRIVATE = SUPPORT['seed'], SUPPORT['uid'], SUPPORT['PRIVATE']
PHASE = 'daily-workspace'
verify_plan = runpy.run_path(str(ROOT / 'tests/acceptance/search_plan.py'))['verify_plan']
MIGRATION = runpy.run_path(str(ROOT / 'tests/acceptance/09.py'))


def verify_upgrade(app, cluster, files, host, artifacts):
    """Open the signed application on an actual v1 workspace and press its upgrade button."""
    initial = cluster.state()['database']
    legacy = cluster.newdb()
    version, checksum, sql = cluster.registry[0]
    migration = MIGRATION['storage_migrations']
    cluster.sql(sql + migration.CREATE_LEDGER + migration.record(version, checksum), legacy, transaction=True)
    cluster.sql(f"INSERT INTO entries(id,body,private) VALUES ('{uid(900)}','{PRIVATE}',true)", legacy)
    workspace = cluster.verify(legacy)
    MIGRATION['atomic'](cluster.active, json.dumps(dict(database=legacy, history=[initial])))
    checks = TRACE['launch_smoke'](app, cluster, files, 'schema-upgrade', host, artifacts)
    require(checks == {'schema': '1→3', 'action': 'backup+upgrade+reconnect'}, 'Не проверен переход в окне')
    state = cluster.state()
    current = state['database']
    require(current not in (initial, legacy) and legacy in state['history']
            and cluster.verify_metadata(current) == (3, workspace)
            and cluster.verify_metadata(legacy) == (1, workspace), 'Потеряно исходное пространство')
    require(cluster.sql(f"SELECT body FROM entries WHERE id='{uid(900)}' AND private", current) == PRIVATE,
            'Не сохранена личная запись при обновлении')
    folder, archives = MIGRATION['index_files'](cluster)
    require(archives and (folder / archives[0]['name']).is_file(), 'Нет предмиграционной копии')
    return initial


def verify_search(client, cluster):
    """Run after the UI checks. Never expose the extra search fixtures to the user interface."""
    database = cluster.state()['database']
    require(client.request('health')['schema'] == 3, 'Ожидалась схема 3')
    for index, kind, body in (
        (201, 'action', 'Подготовка маршрута'),
        (202, 'meeting', 'Подготовка маршрута к запуску'),
        (203, 'action', 'Черновик подготовки нового маршрута'),
        (204, 'action', 'Для маршрутов проверили подготовку'),
        (205, 'inbox', 'Новые заметки. ' * 210 + 'Управление ресурсами и тестирование прототипов'),
        (206, 'decision', 'Builds were running on routers TST-25 %_\\'),
        (207, 'action', 'Архивированный пример'),
        (208, 'risk', 'Проверили описание маршрутов и running builds'),
    ):
        client.request('entries.create', id=uid(index), kind=kind, body=body)
    client.request('entries.create', id=uid(209), kind='action', private=True,
                   body='Подготовка маршрута ' + PRIVATE)
    client.request('people.create', id=uid(211), name='Координатор маршрутов', role='Подготовка')
    client.request('projects.create', id=uid(212), title='Подготовка маршрута', jiraKey='NAV-25')
    client.request('projects.create', id=uid(213), title='Подготовка маршрутов')
    client.request('projects.archive', id=uid(213))

    def search(query, **options):
        page = client.request('search.shared', query=query, **options)
        require(PRIVATE not in json.dumps(page, ensure_ascii=False), 'Раскрыт закрытый текст')
        return page

    def check(query, *numbers):
        page = search(query)
        ids = [row['id'] for row in page['items']]
        require(not page.get('nextCursor') and sorted(ids) == sorted(uid(n) for n in numbers),
                f'Неожиданная выдача по синтетическому запросу {query!r} — {ids}')
        return page['items']

    all_matches = check('подготовка маршрута', 201, 202, 203, 204, 211, 212)
    require([row['id'] for row in all_matches[:3]] == [uid(212), uid(201), uid(202)],
            'Точное совпадение и начало строки должны быть первыми')
    check('тип:задача маршрутов подготовка -черновик', 201, 204)
    check('ТИП:ПРОЕКТ "подготовка маршрута"', 212)
    check('тип:человек подготовка маршрутов', 211)
    check('тип:встреча "подготовка маршрута" -"к запуску"')
    check('тип:запись "подготовка маршрута"', 201, 202)
    check('тип:решение router run', 206)
    check('тип:риск builds маршрут', 208)
    check('тип:проект')
    check('-черновик')
    check('TST-25', 206)
    check('%_\\', 206)
    check('"маршрутов подготовка"')
    check(PRIVATE)
    hit = check('прототипы ресурс', 205)[0]
    require('прототипов' in hit['title'] and len(hit['title']) <= 242, 'Потерян фрагмент длинной записи')

    # A cursor must include the FTS score. Result type and UUID alone are not sufficient.
    cursor, collected = None, []
    for _ in range(len(all_matches)):
        page = search('подготовка маршрута', limit=1, cursor=cursor)
        require(len(page['items']) == 1, 'Неверный размер страницы')
        collected += page['items']
        cursor = page.get('nextCursor')
        if not cursor:
            break
    require(not cursor and collected == all_matches, 'Страницы не совпали с полной выдачей')
    first = search('тип:задача подготовка маршрута', limit=1)
    token = first['nextCursor']
    client.request('search.shared', query='тип:задача "подготовка маршрута"', cursor=token, error='VALIDATION')
    cluster.sql(f"UPDATE entries SET private=true WHERE id='{uid(204)}'", database)
    require([item['id'] for item in search('тип:задача подготовка маршрута', cursor=token)['items']]
            == [uid(203)], 'Изменившая видимость запись попала в следующую страницу')
    check('тип:задача подготовка маршрута', 201, 203)
    return token


def verify_records(client, before):
    for original in before:
        current = client.request('entries.get', id=original['id'])
        require(current['revision'] == original['revision'], 'Изменилась ревизия записи')
        require(current == original, 'Изменены данные записи')
    expected = sorted(uid(index) for index in (30, 31, 33))
    page = client.request('entries.list', filters={'kind': 'meeting', 'private': False}, limit=100)
    require(not page.get('nextCursor') and sorted(row['id'] for row in page['items']) == expected,
            'Изменился состав общих встреч')
    # При переходе через полночь UTC назначенные встречи и черновик могут попасть в разные месяцы.
    months = set()
    for entry in before:
        if entry['kind'] == 'meeting':
            stamp = datetime.fromisoformat((entry.get('dueAt') or entry['createdAt']).replace('Z', '+00:00'))
            months.add((stamp.year, stamp.month))
    meetings = []
    for year, month in sorted(months):
        page = client.request('meeting.calendar', year=year, month=month, timeZone='UTC', limit=100)
        require(not page.get('nextCursor'), 'Неожиданная страница календаря')
        meetings.extend(page['items'])
    require(sorted(row['id'] for row in meetings) == expected, 'Пропущены, продублированы или раскрыты встречи')
    require({row['id'] for row in meetings if row['scheduled']} == {uid(30), uid(31)},
            'Изменилось время встреч')


def verify_window(checks, target):
    require(checks == dict(agenda='public+dated+open', history='toolbar+keyboard+collapsed',
                           draft='preserved', planner='filters+workload+board'), 'Проверены не все действия')
    sizes = {'overview-design-light': (1440, 900), 'overview-wide-light': (1120, 740),
             'overview-medium-light': (820, 580),
             'overview-compact-dark': (680, 440), 'calendar-wide-light': (1120, 740),
             'project-compact-dark': (680, 440), 'planner-compact-dark': (680, 440),
             'planner-filters-light': (1120, 740)}
    images = {name: LAYOUT['describe'](target / f'{name}.png') for name in sizes}
    scale = images['overview-wide-light']['width'] / 1120
    require(scale > 0, 'Недопустимый масштаб окна')
    for name, (width, height) in sizes.items():
        image = images[name]
        require(abs(image['width'] - width * scale) <= 1 and abs(image['height'] - height * scale) <= 1,
                f'Неверный размер окна {name}')
    require(len({image['sha256'] for image in images.values()}) == len(images), 'Повторные снимки окна')
    for path in [target / 'ui-result.json', *target.glob('*.txt')]:
        require(PRIVATE.encode() not in path.read_bytes(), 'Личный текст в отчёте приложения')
    return images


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
        cluster = Cluster('test', root / 'Daily workspace')
        stack.callback(LAYOUT['dispose_and_check'], cluster)
        cluster.start()
        files = root / 'Fixture files'
        files.mkdir()
        # Set the test marker using the same profile validation as the bundled helper.
        with core(binary, cluster) as client:
            require(client.request('health')['connected'], 'Недоступна исходная тестовая база')
        initial = verify_upgrade(app, cluster, files, host, artifacts)
        with core(binary, cluster, forbidden_stderr=(PRIVATE.encode(),)) as client:
            before = seed(client)
        checks = TRACE['launch_smoke'](app, cluster, files, PHASE, host, artifacts)
        images = verify_window(checks, artifacts / PHASE)
        with core(binary, cluster, forbidden_stderr=(PRIVATE.encode(),)) as client:
            verify_records(client, before)
            token = verify_search(client, cluster)
        with core(binary, cluster) as client:
            client.request('search.shared', query='тип:задача подготовка маршрута', cursor=token, error='VALIDATION')
        plans = verify_plan(cluster, cluster.state()['database'])
        with core(binary, cluster) as client:
            fresh = client.request('search.shared', query='подготовка маршрута', limit=1)['nextCursor']
            client.request('backup.rollback', database=initial, confirmed=True)
            client.request('search.shared', query='подготовка маршрута', cursor=fresh, error='VALIDATION')
            require(client.request('search.shared', query='подготовка маршрута') == {'items': []},
                    'После смены базы выдан результат из прошлого пространства')
    report = json.dumps(dict(checks=checks, images=images, searchIndexes=plans), ensure_ascii=False, indent=2)
    require(PRIVATE not in report, 'Личный текст в итоговом отчёте')
    (artifacts / 'report.json').write_text(report + '\n', encoding='utf-8')
    print('PASS: daily meetings, history, draft, source cards, planner modes and filters, eight distinct window captures')
    print('PASS: signed search, stems, exact phrases, filters, exclusions, private rows, pagination, nine GIN indexes')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--artifacts', type=Path, default=ROOT / 'build/qa/25/after')
    parser.add_argument('--built', action='store_true', help='Use an already signed smoke build')
    run(parser.parse_args())
