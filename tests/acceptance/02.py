#!/usr/bin/env python3
"""Trace Core acceptance against a disposable PostgreSQL 17 Compose project."""
import contextlib
import json
import os
from pathlib import Path
import selectors
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
sys.path.insert(0, str(ROOT / 'tests'))
from db import Cluster, main as db_main, require
from roundtrip import dispose_and_check

LIMIT = 1 << 20


def message(id, method, params=None, version=1):
    return json.dumps(dict(v=version, id=id, method=method, params=params or {})).encode() + b'\n'


class Helper:
    def __init__(self, binary, env, stderr):
        self.process = subprocess.Popen([binary], env=env, stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, stderr=stderr)
        self.pending = bytearray()
        self.transcript = bytearray()

    def send(self, data):
        self.process.stdin.write(data)
        self.process.stdin.flush()

    def reply(self, id, *, error=None):
        limit = time.monotonic() + 8
        with selectors.DefaultSelector() as selector:
            selector.register(self.process.stdout, selectors.EVENT_READ)
            while b'\n' not in self.pending:
                require(selector.select(max(0, limit - time.monotonic())), 'Таймаут ответа helper')
                chunk = os.read(self.process.stdout.fileno(), 65536)
                require(chunk, 'Helper завершился до ответа')
                self.transcript.extend(chunk)
                self.pending.extend(chunk)
                require(len(self.pending) <= 2 * LIMIT, 'Ответ helper превышает лимит')
        line, _, rest = self.pending.partition(b'\n')
        self.pending = bytearray(rest)
        require(len(line) <= LIMIT, 'Ответ helper превышает лимит')
        try:
            value = json.loads(line.decode('utf-8'))
        except (ValueError, UnicodeError):
            raise AssertionError('stdout helper содержит данные вне протокола') from None
        require(isinstance(value, dict) and type(value.get('v')) is int and value['v'] == 1
                and 'id' in value and value['id'] == id, 'Неверная версия или id ответа')
        if error is not None:
            details = value.get('error')
            require(value.get('ok') is False and isinstance(details, dict)
                    and details.get('code') == error and 'result' not in value,
                    f'Ожидался код {error}')
            require(isinstance(details.get('message'), str)
                    and type(details.get('retryable')) is bool, 'Неполная ошибка протокола')
            return None
        require(value.get('ok') is True and 'error' not in value
                and isinstance(value.get('result'), dict), 'Ожидался успешный ответ')
        return value['result']

    def request(self, id, method, **kwargs):
        self.send(message(id, method, **kwargs))
        return self.reply(id)

    def finish(self):
        require(self.process.wait(timeout=8) == 0, 'Helper завершился с ошибкой')
        extra = bytes(self.pending) + self.process.stdout.read()
        self.transcript.extend(extra)
        require(not extra, 'Избыточные данные в stdout helper')


@contextlib.contextmanager
def helper(binary, env, password):
    with tempfile.TemporaryFile() as diagnostics:
        app = Helper(binary, env, diagnostics)
        try:
            yield app
        finally:
            if app.process.poll() is None:
                app.process.kill()
                app.process.wait(timeout=8)
            app.transcript.extend(app.process.stdout.read())
            app.process.stdout.close()
            with contextlib.suppress(BrokenPipeError):
                app.process.stdin.close()
            diagnostics.seek(0)
            require(password not in app.transcript and password not in diagnostics.read(),
                    'Секрет появился в stdout или stderr helper')


def check_health(app, workspace, *, problem=None):
    status = app.request('health', 'health')
    require(status.get('profile') == 'test', 'health вернул неверный профиль')
    if problem is None:
        require(status.get('connected') is True and status.get('schema') == 3
                and status.get('workspace') == workspace and 'error' not in status,
                'health не подтвердил подключение, схему и нужное рабочее пространство')
    else:
        error = status.get('error')
        require(status.get('connected') is False and 'schema' in status and status['schema'] is None
                and 'workspace' in status and status['workspace'] is None
                and isinstance(error, dict) and error.get('code') == problem,
                f'health не диагностировал {problem}')
        return error


def check_locked(cluster):
    try:
        with cluster.lock():
            pass
    except BlockingIOError:
        return
    raise AssertionError('Helper не держит shared maintenance.lock')


def check_no_listener(app):
    result = subprocess.run(['lsof', '-nP', '-a', '-p', str(app.process.pid), '-iTCP',
                             '-sTCP:LISTEN'], capture_output=True, timeout=8)
    require(result.returncode == 1 and not result.stdout and not result.stderr,
            'Не удалось подтвердить отсутствие слушающих TCP-сокетов у helper')


def build(output, env, *, tagged):
    command = ['go', 'build', '-mod=readonly', '-trimpath']
    if tagged:
        command.extend(['-tags', 'tracetest'])
    command.extend(['-ldflags', '-X main.profile=test', '-o', str(output), './cmd/trace-core'])
    subprocess.run(command, cwd=ROOT / 'backend', env=env, check=True, timeout=180)


def run():
    os.umask(0o077)
    build_env = dict(os.environ, GOTELEMETRY='off', CGO_ENABLED='0')
    with tempfile.TemporaryDirectory(prefix='trace-core-test-') as tmp, contextlib.ExitStack() as stack:
        root = Path(tmp)
        test_binary = root / 'trace-core-test'
        normal_binary = root / 'trace-core-normal'
        build(test_binary, build_env, tagged=True)
        build(normal_binary, build_env, tagged=False)

        cluster = Cluster('test', root / 'profile')
        while cluster.port in (55432, 55433):
            cluster = Cluster('test', root / 'profile')
        stack.callback(dispose_and_check, cluster)
        cluster.start()
        workspace = cluster.verify(cluster.state()['database'])
        password = cluster.password.read_bytes().strip()
        env = dict(build_env, TRACE_TEST_HOME=str(cluster.home), TRACE_TEST_PORT=str(cluster.port),
                   PGHOST='127.0.0.2', PGPORT='1', PGUSER='invalid', PGDATABASE='postgres',
                   PGPASSWORD='invalid', PGSERVICE='invalid', PGSERVICEFILE=str(root / 'no-service'),
                   PGCONNECT_TIMEOUT='invalid', PGOPTIONS='-c search_path=invalid',
                   PGSSLMODE='require', PGSSLROOTCERT=str(root / 'no-ca'))
        marker = cluster.home / '.trace-test'
        invalid = subprocess.run([test_binary], input=b'', capture_output=True, env=env, timeout=8)
        require(invalid.returncode == 1 and not invalid.stdout and password not in invalid.stderr,
                'Тестовая сборка приняла профиль без маркера')
        marker.write_text(f'Trace test profile\n{cluster.port}\n')
        invalid = subprocess.run([normal_binary], input=b'', capture_output=True, env=env, timeout=8)
        require(invalid.returncode == 1 and not invalid.stdout and password not in invalid.stderr,
                'Обычная сборка приняла профиль test через окружение')

        with helper(test_binary, env, password) as app:
            with cluster.lock(shared=True):
                app.send(message('hello', 'hello') + message('initial', 'health'))
                hello = app.reply('hello')
                require(hello.get('protocol') == 1 and hello.get('profile') == 'test'
                        and isinstance(hello.get('build'), str) and hello['build'],
                        'Некорректные метаданные hello')
                health = app.reply('initial')
                require(health.get('connected') is True and health.get('profile') == 'test'
                        and health.get('schema') == 3 and health.get('workspace') == workspace,
                        'Два запроса не вернули правильные данные')
            check_locked(cluster)
            check_no_listener(app)

            app.send(b'{broken\n' + message('v2', 'hello', version=2)
                     + message('unknown', 'missing')
                     + b'{"v":1,"id":7,"method":"hello","params":{}}\n'
                     + b'{"v":1,"id":"dup","id":"other","method":"hello","params":{}}\n'
                     + b'{"v":1,"id":"utf8","method":"\xff","params":{}}\n'
                     + message('profile', 'hello', params={'profile': 'prod'}))
            for id, code in ((None, 'BAD_REQUEST'), ('v2', 'UNSUPPORTED_VERSION'),
                             ('unknown', 'UNKNOWN_METHOD'), (None, 'BAD_REQUEST'),
                             (None, 'BAD_REQUEST'), (None, 'BAD_REQUEST'),
                             ('profile', 'BAD_REQUEST')):
                app.reply(id, error=code)
            app.send(b'x' * (LIMIT + 1) + b'\n' + message('next', 'hello'))
            app.reply(None, error='BAD_REQUEST')
            app.reply('next')
            largest_id = 'я' * 512
            app.send(message(largest_id, 'hello') + message(largest_id + 'a', 'shutdown')
                     + message('<' * 180000, 'shutdown') + message('alive', 'hello'))
            app.reply(largest_id)
            app.reply(None, error='BAD_REQUEST')
            app.reply(None, error='BAD_REQUEST')
            app.reply('alive')

            database = cluster.state()['database']
            cluster.sql('UPDATE public.trace_meta SET schema_version=4;', database)
            check_health(app, workspace, problem='INCOMPATIBLE_SCHEMA')
            cluster.sql('UPDATE public.trace_meta SET schema_version=3;', database)
            check_health(app, workspace)
            cluster.compose('stop', 'db')
            try:
                check_health(app, workspace, problem='DB_UNAVAILABLE')
                require(app.request('offline', 'hello').get('profile') == 'test',
                        'hello недоступен при остановленной базе')
                check_locked(cluster)
            finally:
                db_main(['up'], cluster_factory=lambda _: cluster)
            check_health(app, workspace)
            app.process.stdin.close()
            app.finish()
        with cluster.lock():
            pass

        with contextlib.ExitStack() as busy_helper:
            with cluster.lock():
                app = busy_helper.enter_context(helper(test_binary, env, password))
                check_health(app, workspace, problem='BUSY')
                try:
                    db_main(['up'], cluster_factory=lambda _: cluster)
                except BlockingIOError:
                    pass
                else:
                    raise AssertionError('db-up запустился при эксклюзивной блокировке')
            check_health(app, workspace)
            check_locked(cluster)
            require(app.request('stop', 'shutdown').get('acknowledged') is True,
                    'shutdown не подтвердил завершение')
            app.finish()
        with cluster.lock():
            saved_pointer = cluster.active.read_bytes()
            cluster.active.unlink()
        try:
            with helper(test_binary, env, password) as app:
                error = check_health(app, workspace, problem='DB_UNAVAILABLE')
                require('active.json' in error.get('message', ''), 'Не диагностирован потерянный указатель')
                require(not cluster.active.exists(), 'health создал указатель')
                app.process.stdin.close()
                app.finish()
        finally:
            with cluster.lock():
                cluster.active.write_bytes(saved_pointer)

    print('PASS: trace-core NDJSON, test profile, TCP PostgreSQL, recovery, locks, EOF and shutdown')


if __name__ == '__main__':
    run()
