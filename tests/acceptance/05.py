#!/usr/bin/env python3
"""Exercise Inbox over two real Core processes and a disposable PostgreSQL 17 volume."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import time
import uuid

ROOT = Path(__file__).resolve().parents[2]
support = runpy.run_path(str(ROOT / 'tests' / 'acceptance' / '04.py'))
Cluster = support['Cluster']
core = support['core']
dispose_and_check = support['dispose_and_check']
require = support['require']

BASE_TIME = '2027-01-02T03:04:05.123456Z'


def uuid_for(index):
    return str(uuid.UUID(int=index))


def create(client, id, body, **fields):
    return client.request('entries.create', id=id, kind='inbox', body=body, **fields)


def patch(client, id, revision, fields, *, error=None, **scope):
    return client.request('entries.update', id=id, expectedRevision=revision, patch=fields, error=error, **scope)


def assert_pagination(client, cluster):
    expected = [uuid_for(index) for index in range(101, 0, -1)]
    for id in reversed(expected):
        reply = create(client, id, f'Синтетическая запись {id[-4:]} 📝')
        require(reply == {'id': id, 'revision': 1}, 'Неверный результат create')
    database = cluster.state()['database']
    cluster.sql(f"UPDATE public.entries SET created_at='{BASE_TIME}';", database)
    actual = []
    cursor = None
    for _ in range(3):
        page = client.request('entries.list', filters={'kind': 'inbox', 'status': 'open'},
                              limit=50, cursor=cursor)
        actual.extend(item['id'] for item in page['items'])
        require(all(item['createdAt'] == BASE_TIME for item in page['items']), 'Потеря микросекунд')
        cursor = page['nextCursor']
    require(cursor is None and actual == expected, 'Дубли или пропуски при одинаковом created_at')
    adjacent = create(client, uuid_for(201), 'Разница в одну микросекунду')
    cluster.sql(f"UPDATE public.entries SET created_at='2027-01-02T03:04:05.123457Z' "
                f"WHERE id='{adjacent['id']}';", database)
    page = client.request('entries.list', limit=1)
    require(page['items'][0]['id'] == adjacent['id'] and page['nextCursor'], 'Не выбран свежий элемент')
    following = client.request('entries.list', limit=1, cursor=page['nextCursor'])
    require(following['items'][0]['id'] == expected[0], 'Cursor округлил микросекунды')
    client.request('entries.list', filters={'sort': 'body; SELECT 1'}, error='VALIDATION')
    client.request('entries.list', limit=101, error='VALIDATION')
    client.request('entries.list', cursor='invalid', error='VALIDATION')
    create(client, uuid_for(202), '\u00a0 \n\t', error='VALIDATION')
    create(client, uuid_for(203), 'ё' * 8193, error='VALIDATION')


def assert_writes(client, other, cluster):
    database = cluster.state()['database']
    owner, missing = uuid_for(301), uuid_for(302)
    failed, id = uuid_for(303), uuid_for(304)
    cluster.sql(f"INSERT INTO public.people(id,name) VALUES ('{owner}','Участник теста');", database)
    create(client, failed, 'Ошибка участника', participants=[owner, missing], error='VALIDATION')
    client.request('entries.get', id=failed, error='NOT_FOUND')
    require(cluster.sql(f"SELECT count(*) FROM public.participants WHERE entry_id='{failed}';", database) == '0',
            'Участники записались после отката')
    first = create(client, id, '  Исходный текст 🧪 ', ownerId=owner, participants=[owner],
                   dueAt='2027-01-02T06:04:05.123456+03:00')
    repeat = create(other, id, 'Исходный текст 🧪', ownerId=owner,
                    participants=[owner], dueAt=BASE_TIME)
    require(first == repeat, 'Нормализованный повтор не идемпотентен')

    for tag, actor in (('a', client), ('b', other)):
        actor.send(id=tag, method='entries.update', params={
            'id': id, 'expectedRevision': 1, 'patch': {'body': f'Правка клиента {tag}'},
        })
    replies = [client.read(), other.read()]
    winners = [response for response in replies if response['ok']]
    losers = [response for response in replies if not response['ok']]
    require(len(winners) == 1 and len(losers) == 1
            and losers[0]['error']['code'] == 'CONFLICT' and winners[0]['result']['revision'] == 2,
            'Два клиента сохранили одну ревизию')
    current = winners[0]['result']
    require(current['ownerId'] == owner and current['participants'] == [owner] and current['dueAt'] == BASE_TIME,
            'Patch без поля изменил связь или срок')
    require(create(client, id, 'Исходный текст 🧪', ownerId=owner, participants=[owner],
                   dueAt=BASE_TIME)['revision'] == 2, 'Изменение записи уничтожило fingerprint')
    create(client, id, current['body'], ownerId=owner, participants=[owner], dueAt=BASE_TIME, error='CONFLICT')
    patch(client, id, 2, {'participants': [missing], 'body': 'Не должно сохраниться'}, error='VALIDATION')
    require(client.request('entries.get', id=id) == current, 'Ошибка участника изменила запись')
    cleared = patch(client, id, 2, {'ownerId': None, 'participants': [], 'dueAt': None})
    require(cleared['ownerId'] is None and cleared['dueAt'] is None and cleared['participants'] == []
            and cleared['revision'] == 3, 'Явный null не снял связь')
    completed = client.request('entries.complete', id=id, expectedRevision=3)
    require(completed['doneAt'] is not None and completed['revision'] == 4, 'Запись не завершена')
    other.request('entries.reopen', id=id, expectedRevision=3, error='CONFLICT')
    reopened = other.request('entries.reopen', id=id, expectedRevision=4)
    require(reopened['doneAt'] is None and reopened['revision'] == 5, 'Запись не открыта повторно')
    return reopened


def assert_legacy_and_privacy(client, cluster):
    database = cluster.state()['database']
    legacy, changed = uuid_for(400), uuid_for(401)
    private, child = uuid_for(402), uuid_for(403)
    cluster.sql(
        f"INSERT INTO public.entries(id,body,revision) VALUES ('{legacy}','Старое исходное',1),"
        f"('{changed}','Старое с правками',2);", database,
    )
    patch(client, legacy, 1, {'body': 'Старое отредактировано'})
    require(create(client, legacy, 'Старое исходное')['revision'] == 2, 'Первая правка потеряла исходный fingerprint')
    create(client, changed, 'Старое с правками', error='CONFLICT')

    create(client, private, 'Приватный синтетический текст', private=True)
    create(client, child, 'Публичная дочерняя запись')
    cluster.sql(f"UPDATE public.entries SET parent_id='{private}' WHERE id='{child}';", database)
    current = client.request('entries.get', id=child)
    require(current['parentId'] is None, 'Общая карточка раскрыла приватного родителя')
    page = client.request('entries.list', limit=20)
    require(all(item['id'] != private and item['parentId'] != private for item in page['items']),
            'Общий список раскрыл приватные данные')
    client.request('entries.get', id=private, error='NOT_FOUND')
    patch(client, private, 1, {'body': 'Попытка без scope'}, error='NOT_FOUND')
    client.request('entries.complete', id=private, expectedRevision=1, error='NOT_FOUND')
    client.request('entries.reopen', id=private, expectedRevision=1, error='NOT_FOUND')
    require(client.request('entries.get', id=private, private=True)['revision'] == 1, 'Приватная карточка изменилась')
    require([item['id'] for item in client.request('entries.list', filters={'private': True})['items']] == [private],
            'Приватный фильтр не изолирован')
    public_update = patch(client, child, 1, {'body': 'Обновлённая публичная запись'})
    require(public_update['parentId'] is None, 'Ответ update раскрыл приватного родителя')
    private_complete = client.request('entries.complete', id=private, expectedRevision=1, private=True)
    require(private_complete['private'] is True and private_complete['revision'] == 2,
            'Приватную запись нельзя завершить в соответствующем разделе')


def assert_response_budget(client, cluster):
    database = cluster.state()['database']
    people = [uuid_for(index) for index in range(10000, 36700)]
    cluster.sql("INSERT INTO public.people(id,name) "
                "SELECT ('00000000-0000-0000-0000-' || lpad(to_hex(n),12,'0'))::uuid, 'Синтетика' "
                "FROM generate_series(10000,36699) n;", database)
    def compact_request(method, **params):
        frame = json.dumps(dict(v=1, id='large', method=method, params=params), separators=(',', ':')).encode()
        require(len(frame) <= 1 << 20, 'Проверка DTO отправила слишком большой входной кадр')
        client.process.stdin.write(frame + b'\n')
        client.process.stdin.flush()
        client.final('large', error='IO')

    rejected = uuid_for(600)
    compact_request('entries.create', id=rejected, kind='inbox', body='Запись с большим результатом', participants=people)
    client.request('entries.get', id=rejected, error='NOT_FOUND')
    ordinary = uuid_for(601)
    create(client, ordinary, 'Обычная запись')
    compact_request('entries.update', id=ordinary, expectedRevision=1, patch={'participants': people})
    original = client.request('entries.get', id=ordinary)
    require(original['revision'] == 1 and original['participants'] == [], 'DTO превысил лимит после commit')


def run(*, inbox_only=False):
    os.umask(0o077)
    endpoint = subprocess.check_output(
        ['docker', 'context', 'inspect', '--format', '{{(index .Endpoints "docker").Host}}'],
        text=True, timeout=8,
    ).strip()
    require(endpoint.startswith('unix:///') and
            (not os.getenv('DOCKER_HOST') or os.environ['DOCKER_HOST'].startswith('unix:///')),
            'Нужен локальный Unix-контекст Docker')
    with tempfile.TemporaryDirectory(prefix='trace-core-test-') as tmp, contextlib.ExitStack() as stack:
        root = Path(tmp)
        binary = root / 'trace-core'
        subprocess.run(['go', 'build', '-mod=readonly', '-tags', 'tracetest', '-ldflags',
                        '-X main.profile=test', '-o', binary, './cmd/trace-core'],
                       cwd=ROOT / 'backend', env=dict(os.environ, GOTELEMETRY='off'), check=True, timeout=180)
        cluster = Cluster('test', root / 'Inbox')
        require(cluster.port not in (55432, 55433), 'Тестовый порт совпал с постоянным')
        stack.callback(dispose_and_check, cluster)
        cluster.start()
        with core(binary, cluster) as first, core(binary, cluster) as second:
            assert_pagination(first, cluster)
            reopened = assert_writes(first, second, cluster)
            assert_legacy_and_privacy(first, cluster)
            assert_response_budget(second, cluster)
        uncertain_id = uuid_for(700)
        with core(binary, cluster) as uncertain:
            uncertain.send(id='uncertain', method='entries.create',
                           params={'id': uncertain_id, 'kind': 'inbox', 'body': 'Сохранено до потери ответа'})
            # Observe commit without reading the response, then shut down the first client.
            deadline = time.monotonic() + 6
            while not cluster.sql(f"SELECT 1 FROM public.entries WHERE id='{uncertain_id}';",
                                  cluster.state()['database']):
                require(time.monotonic() < deadline, 'Первый клиент не записал черновик')
                time.sleep(0.02)
        with core(binary, cluster) as restarted:
            require(restarted.request('entries.get', id=reopened['id']) == reopened,
                    'Ревизия, текст или статус потерялись после перезапуска')
            observed = restarted.request('entries.get', id=uncertain_id)
            require(observed['body'] == 'Сохранено до потери ответа', 'Потерян результат первого create')
            create(restarted, uncertain_id, observed['body'])
            require(cluster.sql(f"SELECT count(*) FROM public.entries WHERE id='{uncertain_id}';",
                                cluster.state()['database']) == '1', 'Повтор добавил дубликат')
    if not inbox_only:
        ui = runpy.run_path(str(ROOT / 'tests' / 'acceptance' / '03.py'))
        ui['run'](quick=True)
    print('PASS: Inbox keyset, two clients, revision, transactions, privacy, proof of commit and restart')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--inbox-only', action='store_true', help='After 03 --quick-check, exercise only Inbox')
    run(inbox_only=parser.parse_args().inbox_only)
