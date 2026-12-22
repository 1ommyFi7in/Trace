#!/usr/bin/env python3
"""Exercise directory, linked entries and portable attachments on fresh PostgreSQL volumes."""
import contextlib
import hashlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[2]
support = runpy.run_path(str(ROOT / 'tests' / 'acceptance' / '04.py'))
Cluster = support['Cluster']
core = support['core']
dispose_and_check = support['dispose_and_check']
inspect_storage = support['inspect_storage']
require = support['require']

MAX_SIZE = 10 * 1024 * 1024


def identifier(index):
    return str(uuid.UUID(int=index))


def create_entry(client, id, body, *, kind='inbox', **params):
    return client.request('entries.create', id=id, kind=kind, body=body, **params)


def edit_entry(client, id, revision, patch, **params):
    return client.request('entries.update', id=id, expectedRevision=revision, patch=patch, **params)


def ids(page):
    return {item['id'] for item in page['items']}


def links(client, other, cluster):
    person, namesake, secret_person, unseen = [identifier(n) for n in range(1, 5)]
    for id, role in ((person, 'Ведущий'), (namesake, 'Разработка'), (secret_person, 'Личная связь')):
        client.request('people.create', id=id, name='Имя Фамилия', role=role)
    people = client.request('people.list', limit=1)
    require(len(people['items']) == 1 and people['nextCursor'] == person, 'Неверная страница людей')
    require(ids(client.request('people.list', cursor=people['nextCursor'])) == {namesake, secret_person},
            'Однофамильцы потерялись при пагинации')
    require(client.request('people.update', id=namesake, patch={'role': 'Аналитик'})['role'] == 'Аналитик',
            'Роль не изменилась')
    project, missing_project = identifier(11), identifier(12)
    created = client.request('projects.create', id=project, title='Проект 🗂', leadId=person,
                             jiraKey='TRACE-22', state='planned', targetDate='2027-04-30')
    require(created['leadId'] == person and created['targetDate'] == '2027-04-30', 'Потеря полей проекта')
    updated = client.request('projects.update', id=project, patch={'state': 'active', 'jiraKey': None})
    require(updated['state'] == 'active' and updated['jiraKey'] is None and updated['leadId'] == person,
            'Patch проекта изменил непереданную связь')

    entry, private, decision, invalid, old = [identifier(n) for n in range(21, 26)]
    create_entry(client, entry, 'Задача из Inbox', projectId=project, ownerId=person,
                 participants=[person, namesake])
    create_entry(client, decision, 'Синтетическое решение', kind='decision', projectId=project, parentId=entry)
    create_entry(client, private, 'Приватная тестовая запись', private=True, projectId=project,
                 ownerId=secret_person, participants=[secret_person])
    switched = edit_entry(client, entry, 1, {'kind': 'waiting'})
    require(switched['id'] == entry and switched['kind'] == 'waiting' and switched['projectId'] == project,
            'Преобразование Inbox скопировало запись или потеряло связи')
    project_view = client.request('entries.list', filters={'projectId': project})
    person_view = client.request('entries.list', filters={'personId': person, 'status': 'open'})
    require(ids(project_view) == {entry, decision} and ids(person_view) == {entry}
            and len(person_view['items']) == 1, 'Связанные карточки раскрыли приватное или продублировали запись')
    require(ids(client.request('people.list', projectId=project)) == {person, namesake},
            'Люди проекта раскрыли связь из приватной записи')
    require(ids(client.request('entries.list', filters={'personId': secret_person})) == set(),
            'Карточка человека раскрыла приватную запись')

    create_entry(client, invalid, 'Неверный участник', projectId=project,
                 participants=[person, unseen], error='VALIDATION')
    client.request('entries.get', id=invalid, error='NOT_FOUND')
    edit_entry(client, entry, switched['revision'], {'projectId': missing_project, 'body': 'Не сохранять'},
               error='VALIDATION')
    require(client.request('entries.get', id=entry) == switched, 'Отказ связи изменил запись')
    edit_entry(client, entry, switched['revision'], {'parentId': decision}, error='VALIDATION')
    edit_entry(client, entry, switched['revision'], {'parentId': private}, error='VALIDATION')

    left, right = identifier(31), identifier(32)
    create_entry(client, left, 'Первая ветвь')
    create_entry(other, right, 'Вторая ветвь')
    for tag, current, parent, ctx in (('left', left, right, client), ('right', right, left, other)):
        ctx.send(id=tag, method='entries.update', params={'id': current, 'expectedRevision': 1,
                                                        'patch': {'parentId': parent}})
    result = [client.read(), other.read()]
    require(sum(reply.get('ok') is True for reply in result) == 1 and
            sum(reply.get('error', {}).get('code') == 'VALIDATION' for reply in result) == 1,
            'Конкурентное изменение создало цикл')
    require(sum(client.request('entries.get', id=id)['parentId'] is not None for id in (left, right)) == 1,
            'В базе возник цикл или потерялась валидная связь')

    database = cluster.state()['database']
    fields05 = dict(kind='inbox', body='05 fingerprint', projectId=None, ownerId=None,
                    participants=[], dueAt=None, followUpAt=None, private=False)
    digest = hashlib.sha256(json.dumps(fields05, separators=(',', ':')).encode()).hexdigest()
    cluster.sql(f"INSERT INTO entries(id,body) VALUES ('{old}','05 fingerprint'); "
                f"INSERT INTO preferences(key,value) VALUES ('system.entries.create.{old}',to_jsonb('{digest}'::text));",
                database)
    edit_entry(client, old, 1, {'parentId': entry, 'body': 'Связь после 05'})
    require(create_entry(client, old, '05 fingerprint')['revision'] == 2,
            'Билет 06 изменил канонический fingerprint 05')
    with_parent = identifier(35)
    create_entry(client, with_parent, 'Исходный parent', parentId=entry)
    create_entry(client, with_parent, 'Исходный parent', parentId=decision, error='CONFLICT')

    done = client.request('entries.complete', id=entry, expectedRevision=switched['revision'])
    require(done['doneAt'] is not None and entry not in ids(client.request(
        'entries.list', filters={'personId': person, 'status': 'open'})), 'Завершение не видно в карточке')
    require(entry in ids(client.request('entries.list', filters={'projectId': project, 'status': 'completed'})),
            'Проект не показывает завершение')
    require(client.request('people.archive', id=person)['archivedAt'] and
            client.request('projects.archive', id=project)['archivedAt'], 'Архив не записан')
    require(person not in ids(client.request('people.list')) and project not in ids(client.request('projects.list'))
            and project in ids(client.request('projects.list', includeArchived=True)), 'Архив попал в новую выборку')
    require(client.request('projects.get', id=project)['leadId'] == person and
            client.request('people.get', id=person)['archivedAt'], 'Потеря архивной карточки')
    archived_links = edit_entry(client, entry, done['revision'], {'body': 'Архивные связи сохранены'})
    require(archived_links['ownerId'] == person and archived_links['projectId'] == project
            and person in archived_links['participants'], 'Редактирование потеряло архивные связи')
    create_entry(client, identifier(41), 'Новый архивный проект', projectId=project, error='VALIDATION')
    create_entry(client, identifier(42), 'Новый архивный участник', participants=[person], error='VALIDATION')
    client.request('projects.create', id=identifier(43), title='Архивный ведущий', leadId=person, error='VALIDATION')
    return entry, private


def attachment_roundtrip(binary, first, second, root):
    payload = root / 'binary with spaces.bin'
    data = (b'\x00\xffAB' * (MAX_SIZE // 4))
    payload.write_bytes(data)
    too_big = root / 'too big.bin'
    too_big.write_bytes(data + b'\x00')
    directory = root / 'Selected folder'
    directory.mkdir()
    foreign = directory / 'untouched.bin'
    foreign.write_bytes(b'keep')
    elsewhere = root / 'Unselected' / 'subfolder'
    elsewhere.mkdir(parents=True)
    link = directory / 'link'
    link.symlink_to(elsewhere, target_is_directory=True)
    id, private_id = identifier(101), identifier(102)
    with core(binary, first) as client, core(binary, first) as other:
        entry, private = links(client, other, first)
        client.request('attachments.add', entryId=entry, id=identifier(103), path=str(too_big), error='VALIDATION')
        client.request('attachments.add', entryId=entry, id=id, path=str(payload), filename='../escape',
                       error='VALIDATION')
        added = client.request('attachments.add', entryId=entry, id=id, path=str(payload))
        require(added['size'] == MAX_SIZE and added['filename'] == payload.name and 'content' not in added,
                'Граница вложения или metadata неверны')
        require(client.request('attachments.add', entryId=entry, id=id, path=str(payload)) == added,
                'Повтор операции создал конфликт')
        client.request('attachments.add', entryId=private, id=private_id, path=str(payload), error='NOT_FOUND')
        small = root / 'small'
        small.write_bytes(b'\x00x')
        client.request('attachments.add', entryId=private, id=private_id, path=str(small), private=True)
        client.request('attachments.list', entryId=private, error='NOT_FOUND')
        client.request('attachments.save', entryId=private, id=private_id, directory=str(directory), error='NOT_FOUND')
        client.request('attachments.remove', entryId=private, id=private_id, error='NOT_FOUND')
        require(ids(client.request('attachments.list', entryId=private, private=True)) == {private_id},
                'Потеряно приватное вложение')
        require(ids(client.request('attachments.list', entryId=entry)) == {id},
                'Отказ или повтор создал вложение')
        client.request('attachments.save', entryId=entry, id=id, directory=str(directory), filename='../escape',
                       error='VALIDATION')
        client.request('attachments.save', entryId=entry, id=id, directory=str(link) + '/..', filename='escape',
                       error='VALIDATION')
        client.request('attachments.save', entryId=entry, id=id, directory=str(directory), filename=foreign.name,
                       error='CONFLICT')
        require(foreign.read_bytes() == b'keep' and set(directory.iterdir()) == {foreign, link},
                'Ошибка публикации затронула чужой файл или оставила staging')
        exports = root / 'Exports'
        exports.mkdir()
        archive = client.request('backup.export', directory=str(exports))['path']

    require(first.password.read_bytes() != second.password.read_bytes(), 'Целевой профиль использует прежний пароль')
    with core(binary, second) as client:
        approval = client.request('backup.inspect', path=archive)['fingerprint']
        client.request('backup.restore', path=archive, confirmed=True, fingerprint=approval)
        require(ids(client.request('attachments.list', entryId=entry)) == {id},
                'Metadata вложения отсутствуют после переноса')
        result = client.request('attachments.save', entryId=entry, id=id, directory=str(directory))
        saved = Path(result['path'])
        require(saved.parent == directory and saved.read_bytes() == data, 'Бинарное вложение изменилось при переносе')
        require(client.request('attachments.remove', entryId=entry, id=id)['removed'] is True
                and not client.request('attachments.list', entryId=entry)['items']
                and client.request('entries.get', id=entry)['id'] == entry,
                'Удаление вложения затронуло запись или не сработало')
    with core(binary, first) as original:
        require(ids(original.request('attachments.list', entryId=entry)) == {id}, 'Действия на B затронули A')


def run():
    os.umask(0o077)
    host = subprocess.check_output(
        ['docker', 'context', 'inspect', '--format', '{{(index .Endpoints "docker").Host}}'],
        text=True, timeout=8,
    ).strip()
    require(host.startswith('unix:///') and
            (not os.getenv('DOCKER_HOST') or os.environ['DOCKER_HOST'].startswith('unix:///')),
            'Нужен локальный Unix-контекст Docker')
    with tempfile.TemporaryDirectory(prefix='trace-core-test-') as tmp, contextlib.ExitStack() as stack:
        root = Path(tmp)
        binary = root / 'trace-core'
        subprocess.run(['go', 'build', '-mod=readonly', '-tags', 'tracetest', '-ldflags',
                        '-X main.profile=test', '-o', binary, './cmd/trace-core'],
                       cwd=ROOT / 'backend', env=dict(os.environ, GOTELEMETRY='off'), check=True, timeout=180)
        first, second = Cluster('test', root / 'A'), Cluster('test', root / 'B')
        require(first.port != second.port and not {first.port, second.port} & {55432, 55433},
                'Конфликт тестовых портов')
        for cluster in (first, second):
            stack.callback(dispose_and_check, cluster)
            cluster.start()
        require(inspect_storage(first) != inspect_storage(second), 'Тесты разделяют один том')
        attachment_roundtrip(binary, first, second, root)
    print('PASS: linked people, projects, privacy, archive, concurrent parent edges, attachment limits and portable bytes')


if __name__ == '__main__':
    run()
