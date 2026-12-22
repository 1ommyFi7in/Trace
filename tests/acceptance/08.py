#!/usr/bin/env python3
"""Check atomic meetings, private evidence and local quarter exports on disposable PostgreSQL."""
import contextlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[2]
SUPPORT = runpy.run_path(str(ROOT / 'tests' / 'acceptance' / '04.py'))
Cluster, core, require = SUPPORT['Cluster'], SUPPORT['core'], SUPPORT['require']
SECRET = 'PRIVATE-TRACE-08-SYNTHETIC'
SECRET_BYTES = SECRET.encode()
ZONE = 'America/New_York'
Q1 = dict(year=2027, quarter=1, timeZone=ZONE)
Q2 = dict(year=2027, quarter=2, timeZone=ZONE)


def uid(n):
    return str(uuid.UUID(int=n))


PERSON, SECOND_PERSON, MISSING = uid(1), uid(2), uid(3)
PROJECT = uid(4)
MEETING, MINE, THEIRS, SECOND_MEETING = (uid(n) for n in range(10, 14))
FEEDBACK, GOAL, PRIVATE_MEETING = (uid(n) for n in range(20, 23))
Q1_ITEM, Q2_ITEM, BEFORE, MOVED = (uid(n) for n in range(30, 34))
GROUPS = ('mine', 'theirs', 'past', 'goals')


def group_ids(agenda):
    return {group: {item['id'] for item in agenda[group]} for group in GROUPS}


def find(page, id, key='items'):
    return next((item for item in page[key] if item['id'] == id), None)


def stamp(cluster, id, time):
    cluster.sql(f"UPDATE public.entries SET created_at='{time}' WHERE id='{id}';",
                cluster.state()['database'])


def note(client, id, kind, text, **fields):
    return client.request('entries.create', id=id, kind=kind, body=text, **fields)


def meetings(client, cluster):
    for id, name in ((PERSON, 'Синтетический собеседник'), (SECOND_PERSON, 'Другой участник')):
        client.request('people.create', id=id, name=name)
    client.request('projects.create', id=PROJECT, title='Синтетический проект 08', leadId=PERSON)

    meeting = dict(id=MEETING, body='Итоги синтетической встречи', participants=[PERSON], projectId=PROJECT)
    actions = [dict(id=MINE, body='Моё действие'), dict(id=THEIRS, body='Действие собеседника', ownerId=PERSON)]
    result = client.request('meeting.createWithActions', meeting=meeting, actions=actions)
    require(result == dict(meetingId=MEETING, actionIds=[MINE, THEIRS]), 'Неверный результат создания встречи')
    require(client.request('meeting.createWithActions', meeting=meeting, actions=actions) == result,
            'Точный повтор встречи не идемпотентен')
    client.request('meeting.createWithActions', meeting=meeting,
                   actions=[actions[0], dict(actions[1], body='Различающееся действие')], error='CONFLICT')
    require(client.request('entries.get', id=MEETING)['participants'] == [PERSON], 'Потеря участника встречи')
    for id in (MINE, THEIRS):
        require(client.request('entries.get', id=id)['parentId'] == MEETING, 'Действие не ссылается на встречу')

    broken, first, bad = uid(14), uid(15), uid(16)
    client.request('meeting.createWithActions',
                   meeting=dict(id=broken, body='Не должно сохраниться', participants=[PERSON]),
                   actions=[dict(id=first, body='Валидное действие'),
                            dict(id=bad, body='Невалидное действие', ownerId=MISSING)],
                   error='VALIDATION')
    for id in (broken, first, bad):
        client.request('entries.get', id=id, error='NOT_FOUND')
    rollback = cluster.sql(
        f"SELECT count(*) FROM public.preferences WHERE key IN ('system.meeting.create.{broken}',"
        f"'system.entries.create.{first}','system.entries.create.{bad}');", cluster.state()['database'],
    )
    require(rollback == '0', 'Откат оставил служебные записи')

    client.request('meeting.createWithActions',
                   meeting=dict(id=SECOND_MEETING, body='Следующая встреча', participants=[PERSON, SECOND_PERSON]),
                   actions=[])
    action = client.request('entries.update', id=MINE, expectedRevision=1, patch={'body': 'Изменённое обещание'})
    require(action['revision'] == 2, 'Встреча не использует общий экземпляр действия')
    views = [
        find(client.request('meeting.agenda', personId=PERSON), MINE, 'mine'),
        find(client.request('entries.list', filters={'personId': PERSON}), MINE),
        find(client.request('entries.list', filters={'projectId': PROJECT}), MINE),
    ]
    require(all(view == action for view in views), 'Правки видны по-разному в связанных представлениях')
    agenda = client.request('meeting.agenda', personId=PERSON)
    require(group_ids(agenda) == dict(mine={MINE}, theirs={THEIRS}, past={MEETING, SECOND_MEETING}, goals=set()),
            'Повторные 1:1 или обещания двух сторон вычислены неверно')
    first_page = client.request('meeting.agenda', personId=PERSON, limit=1)
    second_page = client.request('meeting.agenda', personId=PERSON, limit=1, cursor=first_page['nextCursor'])
    require(group_ids(first_page)['mine'] == {MINE} and group_ids(second_page)['theirs'] == {THEIRS},
            'Пагинация повестки пропустила группу')


def personal(client, cluster):
    note(client, FEEDBACK, 'feedback', SECRET + ' заметка', private=True, participants=[PERSON], projectId=PROJECT)
    note(client, GOAL, 'goal', 'Личная синтетическая цель', private=True, participants=[PERSON])
    goal = client.request('entries.update', id=GOAL, expectedRevision=1, private=True,
                          patch={'goalResult': SECRET + ' ручной результат'})
    require(goal['goalResult'] == SECRET + ' ручной результат', 'Не сохранён ручной результат')
    client.request('entries.update', id=GOAL, expectedRevision=2, private=True, patch={'kind': 'action'}, error='VALIDATION')
    client.request('entries.update', id=GOAL, expectedRevision=2, private=True, patch={'private': False}, error='VALIDATION')
    note(client, uid(24), 'goal', 'Новая публичная цель запрещена', error='VALIDATION')
    converted = uid(25)
    note(client, converted, 'goal', 'Проверка смены типа', private=True)
    client.request('entries.update', id=converted, expectedRevision=1, private=True,
                   patch={'goalResult': SECRET + ' удаляемый результат'})
    client.request('entries.update', id=converted, expectedRevision=2, private=True,
                   patch={'kind': 'action', 'private': False, 'goalResult': None, 'body': 'Публичное действие'})
    require('goalResult' not in client.request('entries.get', id=converted),
            'Результат цели сохранился после разрешённой явной конверсии')
    client.request('meeting.createWithActions',
                   meeting=dict(id=PRIVATE_MEETING, body=SECRET + ' встреча', participants=[PERSON], private=True),
                   actions=[])
    for id in (GOAL, FEEDBACK, PRIVATE_MEETING):
        stamp(cluster, id, '2027-03-01T13:00:00Z')
        client.request('entries.get', id=id, error='NOT_FOUND')
    private_agenda = client.request('meeting.agenda', personId=PERSON, private=True)
    require(group_ids(private_agenda)['goals'] == {GOAL} and group_ids(private_agenda)['past'] == {PRIVATE_MEETING},
            'Личная повестка потеряла цель или встречу')
    require(find(private_agenda, GOAL, 'goals')['goalResult'].startswith(SECRET), 'Результат личной цели потерян')
    public = [
        client.request('entries.list'),
        client.request('entries.list', filters={'personId': PERSON}),
        client.request('entries.list', filters={'projectId': PROJECT}),
        client.request('meeting.agenda', personId=PERSON),
        client.request('focus.list', timeZone=ZONE),
        client.request('quarter.list', **Q1),
        client.request('people.get', id=PERSON),
        client.request('projects.get', id=PROJECT),
        client.request('health'),
    ]
    require(all(SECRET not in json.dumps(reply) and 'goalResult' not in json.dumps(reply) for reply in public),
            'Общий ответ раскрыл приватное содержимое или результат цели')


def quarter(client, cluster, directory):
    entries = (
        (Q1_ITEM, 'Безопасный текст\r\n<img src=x>\n![ссылка](https://example.invalid/pixel)\n```',
         '2027-01-01T05:00:00Z'),
        (Q2_ITEM, 'Запись второго квартала', '2027-04-01T04:00:00Z'),
        (BEFORE, 'Запись прошлого квартала', '2027-01-01T04:59:59.999999Z'),
        (MOVED, 'Сначала общая запись', '2027-03-01T13:00:00Z'),
    )
    for id, body, time in entries:
        note(client, id, 'inbox', body)
        stamp(cluster, id, time)
    for id in (MEETING, MINE, THEIRS, SECOND_MEETING):
        stamp(cluster, id, '2027-01-01T04:00:00Z')
    require({item['id'] for item in client.request('quarter.list', **Q1)['items']} == {Q1_ITEM, MOVED}
            and {item['id'] for item in client.request('quarter.list', **Q2)['items']} == {Q2_ITEM},
            'Полуоткрытая граница квартала или критерий createdAt неверны')
    public = dict(Q1, ids=[Q1_ITEM])
    preview = client.request('quarter.preview', **public)
    require('\n    <img src=x>\n    ![' in preview['markdown'] and '\n    ```\n' in preview['markdown'] and
            SECRET not in preview['markdown'], 'Предпросмотр допускает активную разметку')
    public_path = directory / 'public.md'
    client.request('quarter.export', **public, directory=str(directory), filename=public_path.name,
                   fingerprint=preview['fingerprint'])
    require(public_path.read_text() == preview['markdown'], 'Опубликованный Markdown отличается от предпросмотра')
    client.request('quarter.export', **public, directory=str(directory), filename=public_path.name,
                   fingerprint=preview['fingerprint'], error='CONFLICT')
    client.request('quarter.preview', **Q1, ids=[Q1_ITEM, GOAL], error='NOT_FOUND')

    moving = dict(Q1, ids=[MOVED])
    old = client.request('quarter.preview', **moving)
    client.request('entries.update', id=MOVED, expectedRevision=1, patch={'private': True})
    client.request('quarter.export', **moving, directory=str(directory), filename='stale-scope.md',
                   fingerprint=old['fingerprint'], error='NOT_FOUND')
    old_public = client.request('quarter.preview', **public)
    client.request('entries.update', id=Q1_ITEM, expectedRevision=1, patch={'body': 'Текст после предпросмотра'})
    client.request('quarter.export', **public, directory=str(directory), filename='stale-content.md',
                   fingerprint=old_public['fingerprint'], error='CONFLICT')

    selected = dict(Q1, ids=[FEEDBACK, GOAL], private=True)
    private = client.request('quarter.preview', **selected)
    require(SECRET in private['markdown'] and 'Результат, записанный вручную' in private['markdown'],
            'Явное личное превью потеряло выбранные данные')
    client.request('quarter.export', **selected, directory=str(directory), filename='not-confirmed.md',
                   fingerprint=private['fingerprint'], error='VALIDATION')
    client.request('quarter.export', **selected, directory=str(directory), filename='private.md',
                   fingerprint=private['fingerprint'], confirmedPrivate=True)
    require((directory / 'private.md').read_text() == private['markdown'] and SECRET not in public_path.read_text()
            and {path.name for path in directory.iterdir()} == {'public.md', 'private.md'},
            'Неверный личный экспорт или неатомарная публикация')


def test_local_profiles(binary, source, destination, root):
    reports = root / 'Markdown отчёты'
    reports.mkdir()
    backups = root / 'Archive'
    backups.mkdir()
    with core(binary, source, forbidden_stderr=(SECRET_BYTES,)) as client:
        meetings(client, source)
        personal(client, source)
        quarter(client, source, reports)
        common_agenda = client.request('meeting.agenda', personId=PERSON)
        private_agenda = client.request('meeting.agenda', personId=PERSON, private=True)
        note_text = client.request('entries.get', id=FEEDBACK, private=True)
        archive = client.request('backup.export', directory=str(backups))['path']
    require(source.password.read_bytes() != destination.password.read_bytes(), 'Профили используют один пароль')
    with core(binary, destination, forbidden_stderr=(SECRET_BYTES,)) as client:
        preview = client.request('backup.inspect', path=archive)
        client.request('backup.restore', path=archive, fingerprint=preview['fingerprint'], confirmed=True)
        require(client.request('meeting.agenda', personId=PERSON) == common_agenda and
                client.request('meeting.agenda', personId=PERSON, private=True) == private_agenda,
                'Повестка или цель изменилась при переносе')
        require(client.request('entries.get', id=FEEDBACK, private=True) == note_text and
                client.request('entries.get', id=MEETING)['participants'] == [PERSON],
                'Потеря приватной заметки или участников при переносе')
        client.request('entries.get', id=FEEDBACK, error='NOT_FOUND')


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
        binary = root / 'trace-core'
        subprocess.run(['go', 'build', '-mod=readonly', '-tags', 'tracetest', '-ldflags',
                        '-X main.profile=test', '-o', binary, './cmd/trace-core'],
                       cwd=ROOT / 'backend', env=dict(os.environ, GOTELEMETRY='off'), timeout=180, check=True)
        a, b = Cluster('test', root / 'A'), Cluster('test', root / 'B')
        require(a.port != b.port, 'Тестовые порты совпали')
        for cluster in (a, b):
            stack.callback(SUPPORT['dispose_and_check'], cluster)
            cluster.start()
        require(SUPPORT['inspect_storage'](a) != SUPPORT['inspect_storage'](b), 'Тесты разделяют том')
        test_local_profiles(binary, a, b, root)
    print('PASS: atomic meetings, recurring 1:1, private scope, quarter boundaries, preview and complete transfer')


if __name__ == '__main__':
    run()
