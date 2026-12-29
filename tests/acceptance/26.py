#!/usr/bin/env python3
"""Verify work details, search previews and the signed workspace on disposable PostgreSQL."""
import argparse
import contextlib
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
verify_plan = runpy.run_path(str(ROOT / 'tests/acceptance/search_plan.py'))['verify_plan']
PHASE = 'glass-workspace'
PRIVATE = 'TRACE-26-PRIVATE-SYNTHETIC'
ARCHIVED = 'TRACE-26-ARCHIVED-SYNTHETIC'
TITLE = 'Маршрут 26'
BODY = TITLE + '\n' + 'Описание синтетической встречи. ' * 24


def uid(index):
    return f'26000000-0000-4000-8000-{index:012d}'


@contextlib.contextmanager
def temporary_cluster(root):
    cluster = Cluster('test', root)
    with contextlib.ExitStack() as stack:
        stack.callback(LAYOUT['dispose_and_check'], cluster)
        cluster.start()
        yield cluster


def check_details(client, files):
    request = client.request
    require(request('health')['schema'] == 3, 'Ожидалась схема 3')
    person = request('people.create', id=uid(1), name=TITLE, role='Ведущий', team='Разработка')
    require(person['team'] == 'Разработка', 'Команда не сохранена')
    for team in ('Я' * 161, None, 12):
        request('people.update', id=uid(1), patch={'team': team}, error='VALIDATION')
    require(request('people.get', id=uid(1)) == person, 'Некорректная команда изменила карточку')
    request('people.update', id=uid(1), patch={'team': ''})
    require('team' not in request('people.get', id=uid(1)), 'Команда не очищена')
    request('people.update', id=uid(1), patch={'team': 'Аналитика'})
    request('people.create', id=uid(2), name='Участник')
    request('people.create', id=uid(3), name=ARCHIVED)
    request('people.create', id=uid(4), name='Личная связь')
    request('projects.create', id=uid(1), title=TITLE, leadId=uid(1))
    request('projects.create', id=uid(3), title=ARCHIVED)
    request('projects.create', id=uid(4), title='Личный контекст')

    for patch in ({'durationMinutes': 0}, {'durationMinutes': 10081}, {'durationMinutes': 1.5},
                  {'durationMinutes': '30'}, {'meetingType': 'unknown'}, {'meetingType': 3},
                  {'kind': 'action', 'meetingType': 'retro'}, {'kind': 'decision', 'durationMinutes': 10}):
        request('entries.create', **(dict(id=uid(90), kind='meeting', body='Проверка') | patch),
                error='VALIDATION')
    request('entries.get', id=uid(90), error='NOT_FOUND')
    request('meeting.createWithActions',
            meeting=dict(id=uid(1), body=BODY, projectId=uid(1), participants=[uid(3), uid(2), uid(1)],
                         dueAt='2027-01-15T10:00:00Z', durationMinutes=45, meetingType='oneOnOne'),
            actions=[dict(id=uid(10), body='Подготовить отчёт', durationMinutes=10080),
                     dict(id=uid(11), body='Ждать отчёт', kind='waiting', ownerId=uid(1), durationMinutes=1)])
    meeting = request('entries.get', id=uid(1))
    require(meeting['durationMinutes'] == 45 and meeting['meetingType'] == 'oneOnOne',
            'Потеряны реквизиты встречи при пакетной записи')
    request('entries.update', id=uid(1), expectedRevision=1, patch={'durationMinutes': -1}, error='VALIDATION')
    require(request('entries.get', id=uid(1)) == meeting, 'Некорректная правка изменила встречу')
    updated = request('entries.update', id=uid(1), expectedRevision=1,
                      patch=dict(ownerId=uid(1), durationMinutes=60, meetingType='planning'))
    require((updated['durationMinutes'], updated['meetingType']) == (60, 'planning'),
            'Потеряна правка встречи')
    cleared = request('entries.update', id=uid(1), expectedRevision=updated['revision'],
                      patch=dict(durationMinutes=None, meetingType=None))
    require('durationMinutes' not in cleared and 'meetingType' not in cleared, 'Поля встречи не очищены')
    request('entries.update', id=uid(1), expectedRevision=cleared['revision'],
            patch=dict(durationMinutes=30, meetingType='project'))
    request('entries.create', id=uid(12), kind='decision', parentId=uid(1), body='Принять решение')
    request('entries.create', id=uid(13), kind='risk', parentId=uid(1), body='Риск встречи')
    request('entries.create', id=uid(14), kind='action', body='Задача без встречи')
    request('entries.create', id=uid(15), kind='decision', parentId=uid(14), body='Другое решение')
    request('entries.create', id=uid(16), kind='meeting', durationMinutes=90, meetingType='retro',
            body='Конвертация встречи')
    converted = request('entries.update', id=uid(16), expectedRevision=1, patch={'kind': 'action'})
    require('durationMinutes' not in converted and 'meetingType' not in converted,
            'Длительность встречи перенесена в оценку задачи')
    request('entries.create', id=uid(17), kind='action', body='Архивные связи', ownerId=uid(3), projectId=uid(3))
    request('entries.create', id=uid(20), kind='meeting', body=TITLE + ' ' + PRIVATE, private=True,
            ownerId=uid(4), projectId=uid(4), dueAt='2027-01-16T10:00:00Z')
    request('entries.create', id=uid(21), kind='action', body=PRIVATE, parentId=uid(20), private=True)
    request('entries.create', id=uid(22), kind='decision', body=PRIVATE, parentId=uid(20), private=True)
    request('people.archive', id=uid(3))
    request('projects.archive', id=uid(3))

    payload = files / 'attachment.txt'
    payload.write_text('Синтетическое вложение', encoding='utf-8')
    for number in (30, 31):
        request('attachments.add', entryId=uid(1), id=uid(number), path=str(payload))
    require(request('entries.get', id=uid(1))['attachmentCount'] == 2, 'Ошибочный счётчик вложений')
    request('attachments.remove', entryId=uid(1), id=uid(30))
    for number, links in enumerate(({}, {'projectId': uid(1)}, {'ownerId': uid(1)},
                                    {'parentId': uid(1)}, {'participants': [uid(2)]}), 40):
        request('entries.create', id=uid(number), kind='inbox', body='Синтетическое входящее', **links)
    request('attachments.add', entryId=uid(41), id=uid(32), path=str(payload))


def check_inbox(client):
    request = client.request
    page = request('entries.list', filters={'inboxGroup': 'attachments', 'status': 'open'})
    require(len(page['items']) == 1 and not page['nextCursor'] and page['items'][0]['id'] == uid(41)
            and page['items'][0]['attachmentCount'] == 1, 'Неверный фильтр входящих с вложениями')
    filters = {'inboxGroup': 'unassigned', 'status': 'open'}
    first = request('entries.list', filters=filters, limit=100)
    second = request('entries.list', filters=filters, cursor=first['nextCursor'], limit=100)
    rows = first['items'] + second['items']
    require(len(first['items']) == 100 and not second['nextCursor'] and len(rows) == 119
            and len({row['id'] for row in rows}) == 119
            and {row['id'] for row in rows if row['body'] == 'Синтетическое входящее'} == {uid(40)}
            and all(row['kind'] == 'inbox' and not row['private'] and not row['doneAt'] for row in rows),
            'В выборке входящих без связей есть лишние записи или пропуски')
    request('entries.list', filters={'inboxGroup': 'other'}, error='VALIDATION')


def check_projections(client):
    request = client.request
    check_inbox(client)
    person = request('people.get', id=uid(1))
    require(person['team'] == 'Аналитика', 'Команда не сохранилась')
    meeting = request('entries.get', id=uid(1))
    require((meeting['meetingType'], meeting['durationMinutes'], meeting['attachmentCount'])
            == ('project', 30, 1), 'Потеряны свойства встречи или счётчик вложений')
    page = request('entries.list', filters={'kind': 'meeting'})
    require(page['items'] == [meeting] and not page['nextCursor'], 'Состав или свойства встреч изменились')
    calendar = request('meeting.calendar', year=2027, month=1, timeZone='UTC')
    require(len(calendar['items']) == 1 and not calendar['nextCursor'], 'Состав календаря изменился')
    item = calendar['items'][0]
    require(item['id'] == uid(1) and item['scheduled'] and item['title'] == TITLE and item['projectTitle'] == TITLE
            and item['meetingType'] == 'project' and item['durationMinutes'] == 30, 'Неверная карточка календаря')
    for group, expected in (('agreements', {uid(10): 10080, uid(11): 1}), ('decisions', {uid(12): None})):
        page = request('entries.list', filters={'meetingItems': group})
        require(len(page['items']) == len(expected) and not page['nextCursor']
                and {row['id']: row.get('durationMinutes') for row in page['items']} == expected
                and all(row['parentId'] == uid(1) for row in page['items']), 'Неверный фильтр результатов встречи')
        require(not request('entries.list', filters={'meetingItems': group, 'private': True})['items'],
                'Личная запись в общих результатах встречи')
    request('entries.list', filters={'meetingItems': 'other'}, error='VALIDATION')
    context = request('overview.context', entryIds=[uid(1), uid(17), uid(20), uid(99)])
    require(context == dict(inboxCount=123, owners={uid(1): TITLE}, projects={uid(1): TITLE}),
            'Обзор потерял открытые входящие или раскрыл чужие связи')
    require(request('overview.context', entryIds=[]) == dict(inboxCount=123, owners={}, projects={}),
            'Счётчик входящих зависит от набора карточек')
    request('overview.context', entryIds=[uid(1), uid(1)], error='VALIDATION')
    request('overview.context', entryIds=[uid(i) for i in range(201)], error='VALIDATION')


def check_search(client):
    request = client.request
    query = TITLE.lower()
    legacy = request('search.shared', query=query)
    require(legacy == request('search.shared', query=query, preview=False), 'Изменился формат поиска без preview')
    rows = legacy['items']
    require(not legacy.get('nextCursor') and [(row['type'], row['id']) for row in rows] ==
            [(kind, uid(1)) for kind in ('person', 'project', 'entry')], 'Потеряны совпадения с одинаковым UUID')
    for row in rows:
        fields = {'id', 'type', 'title', 'subtitle', 'completed'}
        if row['type'] == 'entry':
            fields.add('kind')
        require(set(row) == fields, 'Устаревший клиент получил дополнительные поля')
    preview = request('search.shared', query=query, preview=True)['items']
    require([{k: v for k, v in row.items() if k != 'preview'} for row in preview] == rows,
            'Предпросмотр изменил порядок или основной фрагмент')
    owner = dict(id=uid(1), type='person', title=TITLE)
    project = dict(id=uid(1), type='project', title=TITLE)
    participant = dict(id=uid(2), type='person', title='Участник')
    require([row['preview'] for row in preview] == [
        dict(text=TITLE, related=[]),
        dict(text=TITLE, related=[owner]),
        dict(text=BODY[:512] + '…', related=[project, owner, participant]),
    ], 'Неверный предпросмотр, повторы или утечка архивной связи')
    first = request('search.shared', query=query, limit=1)
    rest = request('search.shared', query=query, cursor=first['nextCursor'], preview=True)
    require(first['items'] == rows[:1] and rest == {'items': preview[1:]}, 'Предпросмотр нарушил пагинацию')
    for marker in (PRIVATE, ARCHIVED):
        require(request('search.shared', query=marker, preview=True) == {'items': []},
                'Поиск раскрыл личный текст или архивную карточку')
    archived = request('search.shared', query='Архивные связи', preview=True)['items']
    require(len(archived) == 1 and archived[0]['preview']['related'] == [], 'Архивные ссылки доступны в поиске')
    for value in (None, 'true', 1):
        request('search.shared', query=query, preview=value, error='VALIDATION')


def check_storage(binary, cluster, files):
    database = cluster.state()['database']
    with core(binary, cluster, forbidden_stderr=(PRIVATE.encode(),)) as client:
        check_details(client, files)
        # More open inbox rows than the maximum list page, plus two excluded rows.
        cluster.sql("""
            INSERT INTO entries(body) SELECT 'Входящее ' || n FROM generate_series(1, 118) n;
            INSERT INTO entries(body, done_at) VALUES ('Завершено', now());
            INSERT INTO entries(body, private) VALUES ('Личное входящее', true);
        """, database, transaction=True)
        check_projections(client)
        check_search(client)
        archive = client.request('backup.export', directory=str(files))['path']
        fingerprint = client.request('backup.inspect', path=archive)['fingerprint']
        restored = client.request('backup.restore', path=archive, fingerprint=fingerprint, confirmed=True)
        require(restored['database'] != database and restored['database'] == cluster.state()['database'],
                'Архив не восстановлен в отдельную базу')
    with core(binary, cluster, forbidden_stderr=(PRIVATE.encode(),)) as client:
        check_projections(client)
        check_search(client)
        require(client.request('entries.get', id=uid(20), private=True)['body'] == TITLE + ' ' + PRIVATE,
                'Приватная запись потеряна при переносе')
        runpy.run_path(str(ROOT / 'tests/acceptance/task_csv.py'))['verify'](client, files)
        runpy.run_path(str(ROOT / 'tests/acceptance/report_periods.py'))['verify'](client)
    return verify_plan(cluster, cluster.state()['database'], preview=True)


def seed_window(client):
    SUPPORT['seed'](client)
    client.request('entries.create', id=SUPPORT['uid'](51), kind='inbox',
                   body='Обновить требования к доступности навигации и поиску. ' * 45)
    client.request('people.create', id=SUPPORT['uid'](52), name='Дежурный архитектор распределённых сервисов',
                   team='Проектирование и тестирование компонентов ' * 3)
    client.request('entries.update', id=SUPPORT['uid'](20), expectedRevision=1, patch={'durationMinutes': 90})
    return client.request('entries.update', id=SUPPORT['uid'](31), expectedRevision=1,
                          patch=dict(durationMinutes=45, meetingType='project', ownerId=SUPPORT['uid'](1)))


def check_window(target):
    result = json.loads((target / 'ui-result.json').read_text())
    require(result['ok'] is True and result['phase'] == PHASE
            and result['sections'] == 11 and type(result['checks']) is int and result['checks'] > 4000,
            'Нет подтверждения переходов и действий в окне')
    names = ('glass-wide', 'glass-dark', 'glass-compact', 'glass-menu', 'glass-search', 'glass-search-compact',
             'glass-csv-1440', 'glass-csv-680', 'glass-week-1440', 'glass-week-680', 'glass-pinned')
    images = {name: LAYOUT['describe'](target / f'{name}.png') for name in names}
    require(len({image['sha256'] for image in images.values()}) == len(names), 'Повторные снимки окна')
    for layout in ('glass', 'glass-search'):
        wide = images['glass-wide' if layout == 'glass' else layout]
        compact = images[layout + '-compact']
        require(wide['width'] > compact['width'] and wide['height'] > compact['height'],
                'Отсутствуют два размера окна для ' + layout)
    require(images['glass-dark']['width'] == images['glass-wide']['width'] and
            images['glass-dark']['height'] == images['glass-wide']['height'], 'Темы сняты при разном размере окна')
    for path in [target / 'ui-result.json', *target.glob('*.txt')]:
        require(SUPPORT['PRIVATE'].encode() not in path.read_bytes(), 'Личный текст в отчёте окна')
    return dict(sections=result['sections'], checks=result['checks'], images=images)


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
    with tempfile.TemporaryDirectory(prefix='trace-core-test-') as temporary:
        root = Path(temporary).resolve()
        files = root / 'Archives'
        files.mkdir()
        with temporary_cluster(root / 'Storage') as cluster:
            plans = check_storage(binary, cluster, files)
        print('PASS: work details, meeting filters, calendar, overview, archive, CSV, reports, preview and nine GIN indexes',
              flush=True)
        # Keep the window isolated from bulk, archive and search fixtures.
        files = root / 'Fixture files'
        files.mkdir()
        with temporary_cluster(root / 'Workspace') as cluster:
            with core(binary, cluster, forbidden_stderr=(SUPPORT['PRIVATE'].encode(),)) as client:
                require(client.request('health')['connected'], 'Недоступна тестовая база окна')
                seed_window(client)
            TRACE['launch_smoke'](app, cluster, files, PHASE, host, artifacts)
            report = check_window(artifacts / PHASE)
    report['searchIndexes'] = plans
    (artifacts / 'report.json').write_text(json.dumps(report, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    print('PASS: signed workspace, 11 sections at four widths, menu, search and preview')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--artifacts', type=Path, default=ROOT / 'build/qa/26/after')
    parser.add_argument('--built', action='store_true', help='Use an already signed smoke build')
    run(parser.parse_args())
