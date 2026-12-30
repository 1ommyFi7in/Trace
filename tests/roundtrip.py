"""Runs only on disposable Compose projects. A failed cleanup fails the test."""
import contextlib
import io
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
from db import Cluster, ROOT, TABLES, main, pack, require, unpack

checks = unittest.TestCase()


def rows(cluster, name=None):
    if name is None:
        name = cluster.state()['database']
    return [
        cluster.sql(
            "SELECT coalesce(jsonb_agg(x ORDER BY x::text),'[]'::jsonb)::text "
            f"FROM (SELECT to_jsonb(t) x FROM public.{table} t)s;",
            name,
        )
        for table in TABLES
    ]


def docker(*args):
    return subprocess.check_output(['docker', *args], text=True).strip()


def inspect_storage(cluster):
    container = cluster.compose('ps', '-q', 'db').decode().strip()
    require(container, 'Контейнер PostgreSQL отсутствует')
    ports = json.loads(docker('inspect', '--format', '{{json .NetworkSettings.Ports}}', container))
    require(
        ports.get('5432/tcp') == [{'HostIp': '127.0.0.1', 'HostPort': str(cluster.port)}],
        'Порт PostgreSQL должен публиковаться только на loopback',
    )
    mounts = json.loads(docker('inspect', '--format', '{{json .Mounts}}', container))
    data_mounts = [
        mount for mount in mounts if mount['Destination'] == '/var/lib/postgresql/data'
    ]
    require(len(data_mounts) == 1 and data_mounts[0]['Type'] == 'volume', 'Нет именованного тома')
    volume = data_mounts[0]['Name']
    volume_owner = docker(
        'volume', 'inspect', '--format', '{{index .Labels "com.docker.compose.project"}}', volume,
    )
    require(volume_owner == cluster.project, 'Том не принадлежит тестовому проекту')
    return volume


def check_tcp_auth(cluster):
    args = [
        'exec', '-T', 'db', 'sh', '-ec',
        'IFS= read -r PGPASSWORD; export PGPASSWORD; exec psql '
        '-h 127.0.0.1 -p 5432 -U trace_app -d "$1" -w -X -qAt -v ON_ERROR_STOP=1 '
        '-c "SELECT current_user, host(inet_client_addr()), rolsuper, rolcreatedb, rolcreaterole '
        'FROM pg_roles WHERE rolname=current_user;"',
        'sh', cluster.state()['database'],
    ]
    correct = cluster.password.read_bytes().strip()
    wrong = secrets.token_hex(32).encode()
    require(correct != wrong, 'Неверный тестовый пароль совпал с действительным')
    with checks.assertRaises(subprocess.CalledProcessError) as error:
        cluster.compose(*args, data=wrong + b'\n', stderr=subprocess.PIPE)
    require(
        b'password authentication failed' in (error.exception.stderr or b''),
        'Вход по TCP с неверным паролем завершился без ожидаемого отказа аутентификации',
    )
    try:
        result = cluster.compose(*args, data=correct + b'\n', stderr=subprocess.PIPE)
    except subprocess.CalledProcessError:
        raise AssertionError('Вход trace_app с действительным паролем по TCP не удался') from None
    require(result.strip() == b'trace_app|127.0.0.1|f|f|f', 'Роль trace_app или подключение по TCP')


def dispose_and_check(cluster):
    cluster.dispose_test()
    label = f'label=com.docker.compose.project={cluster.project}'
    require(not docker('ps', '-aq', '--filter', label), 'Остались тестовые контейнеры')
    require(not docker('network', 'ls', '-q', '--filter', label), 'Остались тестовые сети')
    require(not docker('volume', 'ls', '-q', '--filter', label), 'Остались тестовые тома')


def cli(cluster, *args):
    main(list(args), cluster_factory=lambda profile: cluster)


def start_with_port_collision(cluster):
    # Keep a real listener between port selection and Docker publishing the port.
    with socket.socket() as listener:
        listener.bind(('127.0.0.1', cluster.port))
        listener.listen()
        occupied = cluster.port
        cli(cluster, 'up')
        require(cluster.port not in (occupied, 55432, 55433), 'Не заменён занятый тестовый порт')


def run():
    os.umask(0o077)
    with tempfile.TemporaryDirectory() as temp, contextlib.ExitStack() as stack:
        root = Path(temp)
        a, b = Cluster('test', root / 'A'), Cluster('test', root / 'B')
        require(a.project != b.project and a.port != b.port, 'Конфликт профилей')
        volumes = []
        for cluster in (a, b):
            stack.callback(dispose_and_check, cluster)
            if cluster is b:
                start_with_port_collision(cluster)
            else:
                cli(cluster, 'up')
            check_tcp_auth(cluster)
            volumes.append(inspect_storage(cluster))
        require(volumes[0] != volumes[1], 'Кластеры используют один том')

        src = a.state()['database']
        old_b = b.state()['database']
        a.sql((ROOT / 'tests/fixture.sql').read_text(), src, transaction=True)
        before = rows(a)
        require(all(x != '[]' for x in before), 'Нет фикстур')
        b.sql("INSERT INTO entries(body) VALUES ('Запись исходной базы B');", old_b)
        original = rows(b)
        archive = a.export(root / 'USB test')
        a.sql("INSERT INTO entries(body) VALUES ('После экспорта');", src)
        source_after_export = rows(a)
        require(source_after_export != before, 'Изменения после экспорта не сохранились')

        pointer = b.active.read_bytes()
        databases = b.databases()
        with b.lock(shared=True), checks.assertRaises(BlockingIOError):
            cli(b, 'restore', '--file', str(archive))
        require(b.active.read_bytes() == pointer and b.databases() == databases,
                'Импорт под блокировкой изменил указатель или создал базу')
        require(rows(b) == original, 'Импорт под блокировкой изменил данные B')

        cli(b, 'restore', '--file', str(archive))
        require(rows(b) == before, 'Потеря или изменение данных')
        cli(b, 'stop')
        cli(b, 'up')
        require(rows(b) == before, 'Потеря после перезапуска')

        state = b.state()
        pointer = b.active.read_bytes()
        corrupt = root / 'bad'
        corrupt.write_bytes(archive.read_bytes()[:128])
        with checks.assertRaises(ValueError):
            cli(b, 'restore', '--file', str(corrupt))
        bogus = root / 'bad.dump'
        bogus.write_bytes(b'PGDMP-invalid PostgreSQL archive')
        pack(bogus, root / 'invalid', b.verify(state['database']))
        with checks.assertRaises(subprocess.CalledProcessError):
            cli(b, 'restore', '--file', str(root / 'invalid'))

        mismatched = a.newdb()
        a.sql((ROOT / 'backend/migrations/001_init.sql').read_text(), mismatched, transaction=True)
        workspace = a.verify(mismatched)
        a.sql('UPDATE public.trace_meta SET schema_version=4;', mismatched)
        dump = root / 'schema4.dump'
        with dump.open('xb') as target:
            a.compose('exec', '-T', 'db', 'pg_dump', '-U', 'trace_app', '-d', mismatched,
                      '--format=custom', '--no-owner', '--no-acl', stdout=target)
        wrong_schema = root / 'wrong-schema.tracebackup'
        pack(dump, wrong_schema, workspace)
        unpack(wrong_schema, root / 'verified.dump')
        databases = set(b.databases())
        with checks.assertRaisesRegex(ValueError, 'Неверная схема или workspace'):
            cli(b, 'restore', '--file', str(wrong_schema))
        candidates = set(b.databases()) - databases
        require(len(candidates) == 1, 'Ожидался один диагностический кандидат')
        rejected = candidates.pop()
        require(b.sql('SELECT schema_version FROM public.trace_meta;', rejected) == '4',
                'Кандидат не содержит восстановленную несовместимую схему')
        require(b.active.read_bytes() == pointer and rows(b) == before,
                'Неудачный импорт затронул активную базу B')
        require(rows(a) == source_after_export and rows(b, old_b) == original,
                'Неудачный импорт затронул исходную базу A или предыдущую базу B')

        cli(b, 'rollback')
        require(b.state()['database'] == old_b and rows(b) == original, 'Ошибка отката')
        require(rows(b, state['database']) == before, 'Откат изменил импортированную базу')

        selected = state['database']
        with checks.assertRaisesRegex(ValueError, 'active.json уже существует'):
            cli(b, 'recover', '--database', selected)
        require(b.state()['database'] == old_b, 'Восстановление перезаписало действующий указатель')
        b.active.unlink()
        with checks.assertRaisesRegex(ValueError, 'Отсутствует active.json'):
            cli(b, 'status')

        databases = b.databases()
        diagnosis = io.StringIO()
        with contextlib.redirect_stderr(diagnosis):
            with checks.assertRaisesRegex(ValueError, 'Есть базы без active.json'):
                cli(b, 'up')
        workspace = b.verify(selected)
        require(
            f'{selected}: workspace {workspace}' in diagnosis.getvalue()
            and f'{rejected}: проверка базы не пройдена' in diagnosis.getvalue(),
            'Диагностика не различает проверенные и неподходящие базы',
        )
        require(not b.active.exists() and b.databases() == databases, 'up создал указатель или новую БД')
        with checks.assertRaisesRegex(ValueError, 'Недопустимое имя БД'):
            cli(b, 'recover', '--database', 'postgres')
        missing = 'trace_' + secrets.token_hex(8)
        with checks.assertRaisesRegex(ValueError, 'Выбранная база отсутствует'):
            cli(b, 'recover', '--database', missing)
        with checks.assertRaisesRegex(ValueError, 'Неверная схема или workspace'):
            cli(b, 'recover', '--database', rejected)
        require(not b.active.exists() and b.databases() == databases,
                'Неуспешное восстановление создало указатель или новую БД')
        recovered = io.StringIO()
        with contextlib.redirect_stdout(recovered):
            cli(b, 'recover', '--database', selected)
        require(recovered.getvalue().strip() == workspace, 'CLI вернул неверный workspace')
        require(b.state() == {'database': selected, 'history': []} and rows(b) == before,
                'Восстановление не выбрало указанную базу B')
        require(rows(b, old_b) == original and rows(a) == source_after_export,
                'Восстановление указателя изменило оставленные данные')

    print('PASS: TCP auth, isolated storage, locks, A -> B, restart, failed restore, rollback, pointer recovery, cleanup')


if __name__ == '__main__':
    run()
