#!/usr/bin/env python3
"""Trace PostgreSQL 17 development and recovery utilities. Python 3.9+."""
import argparse, contextlib, datetime, fcntl, hashlib, json, os, re, secrets
import shutil, signal, socket, stat, subprocess, sys, tempfile, zipfile
from pathlib import Path

import automatic_backup, storage_migrations

ROOT = Path(__file__).resolve().parents[1]
APP = Path.home() / "Library/Application Support"
LIMIT = 8 * 1024**3
TABLE_COLUMNS = {
    'trace_meta': 'singleton,product,schema_version,workspace_id',
    'people': 'id,name,role,archived_at',
    'projects': 'id,title,lead_id,jira_key,state,target_date,archived_at',
    'entries': ('id,kind,body,project_id,owner_id,parent_id,private,due_at,follow_up_at,done_at,'
                'created_at,updated_at,revision'),
    'participants': 'entry_id,person_id',
    'attachments': 'id,entry_id,filename,content_type,content',
    'preferences': 'key,value',
}
TABLES = tuple(TABLE_COLUMNS)
SCHEMA = 3
PROFILE_PORTS = {'dev': 55432, 'prod': 55433}
COMPOSE_TIMEOUT = 60
DATABASE_NAME = re.compile(r'trace_[a-f0-9]{16}')
UTC_TIMESTAMP = re.compile(r'[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?(Z|\+00:00)')
WORKSPACE_ID = re.compile(r'[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}')

class ComposeTimeout(ValueError):
    pass


class DockerUnavailable(ValueError):
    pass


def local_docker():
    host = os.environ.get('DOCKER_HOST')
    if host and not host.startswith('unix:///'):
        raise ValueError('Нужен локальный Unix-контекст Docker.')
    try:
        endpoint = subprocess.check_output(
            ['docker', 'context', 'inspect', '--format', '{{(index .Endpoints "docker").Host}}'],
            text=True, stderr=subprocess.DEVNULL, timeout=8,
        ).strip()
    except (OSError, subprocess.SubprocessError):
        raise DockerUnavailable('Локальный Docker недоступен.') from None
    if not endpoint.startswith('unix:///'):
        raise ValueError('Нужен локальный Unix-контекст Docker.')
    return endpoint if os.environ.get('DOCKER_CONTEXT') else host or endpoint


def require(condition, msg):
    if not condition:
        raise ValueError(msg)

def regular_file(path, flags):
    fd = os.open(path, flags | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    try:
        require(stat.S_ISREG(os.fstat(fd).st_mode), 'Ожидался обычный файл')
        if flags & os.O_EXCL:
            os.fchmod(fd, 0o600)
    except BaseException:
        os.close(fd)
        raise
    return fd


def read_limited(path, limit):
    with open(path, 'rb', opener=regular_file) as source:
        data = source.read(limit + 1)
    require(len(data) <= limit, 'Размер файла вне лимитов')
    return data.decode('utf-8')


def stream_digest(stream):
    h = hashlib.sha256()
    for chunk in iter(lambda: stream.read(1024*1024), b''):
        h.update(chunk)
    return h.hexdigest()

def pack(dump, output, workspace, *, schema=SCHEMA):
    with open(dump, 'rb', opener=regular_file) as source:
        size = os.fstat(source.fileno()).st_size
        require(0 < size <= LIMIT, 'Размер дампа вне лимитов')
        metadata = dict(product='Trace', format=1, pg=17, schema=schema, workspace=workspace,
                        created=datetime.datetime.now(datetime.timezone.utc).isoformat(),
                        sha256=stream_digest(source))
        source.seek(0)
        with open(output, 'xb', opener=regular_file) as archive, zipfile.ZipFile(archive, 'w') as z:
            z.writestr('manifest.json', json.dumps(metadata, sort_keys=True))
            member = zipfile.ZipInfo('database.dump')
            member.file_size = size
            with z.open(member, 'w') as dest:
                shutil.copyfileobj(source, dest, 1024*1024)

def unique_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, 'Повторяющееся поле манифеста')
        result[key] = value
    return result

def unpack(source, target, *, max_schema=SCHEMA):
    with open(source, 'rb', opener=regular_file) as archive, zipfile.ZipFile(archive) as z:
        require(sorted(z.namelist()) == ['database.dump','manifest.json'], 'Состав архива')
        require(all(i.compress_type == zipfile.ZIP_STORED for i in z.infolist()),'Метод сжатия')
        require(z.getinfo('manifest.json').file_size <= 8192,'Размер манифеста')
        require(0 < z.getinfo('database.dump').file_size <= LIMIT,'Размер дампа')
        m = json.loads(z.read('manifest.json'), object_pairs_hook=unique_object)
        require(isinstance(m, dict) and set(m) == {'product', 'format', 'pg', 'schema',
                'workspace', 'created', 'sha256'}, 'Состав манифеста')
        require((m['product'], m['format'], m['pg']) == ('Trace', 1, 17) and
                all(type(m[key]) is int for key in ('format', 'pg', 'schema')) and
                1 <= m['schema'] <= max_schema, 'Несовместимая версия')
        created = m.get('created')
        require(isinstance(created, str) and UTC_TIMESTAMP.fullmatch(created), 'Неверное время UTC')
        utc_base, _, fraction = created.removesuffix('Z').removesuffix('+00:00').partition('.')
        # Python 3.9 accepts exactly 3 or 6 fractional digits in fromisoformat.
        datetime.datetime.fromisoformat(utc_base + '.' + fraction.ljust(6, '0')[:6] + '+00:00')
        require(isinstance(m.get('workspace'), str) and WORKSPACE_ID.fullmatch(m['workspace']), 'Workspace ID')
        with z.open('database.dump') as src, open(target, 'x+b', opener=regular_file) as dst:
            shutil.copyfileobj(src,dst,1024*1024)
            dst.seek(0)
            require(stream_digest(dst)==m.get('sha256'),'Неверная контрольная сумма')
        return m

def atomic(path, value, *, create_only=False):
    with tempfile.NamedTemporaryFile(mode='w', dir=path.parent, delete=False) as t:
        temp = Path(t.name)
        try:
            t.write(value)
            t.flush()
            os.fsync(t.fileno())
            if create_only:
                os.link(temp, path)
            else:
                os.replace(temp, path)
        finally:
            temp.unlink(missing_ok=True)

def choose_test_port(excluded_ports, *, socket_factory=socket.socket):
    with contextlib.ExitStack() as reservations:
        while True:
            sock = reservations.enter_context(socket_factory())
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
            if port not in excluded_ports:
                return port

class Cluster:
    def __init__(self, profile, testroot=None, *, schema_target=SCHEMA, migration_fail=False):
        require(schema_target == SCHEMA or profile == 'test' and testroot is not None and schema_target == 4,
                'Тестовая схема доступна только во временном профиле')
        require(not migration_fail or schema_target == 4, 'Сбой миграции доступен только тестовой схеме')
        self.registry = storage_migrations.load(test_v4=schema_target == 4)
        self.migration_fail = migration_fail
        self.silent_errors = subprocess.DEVNULL
        self.docker_host = None
        if testroot is None:
            require(profile in ('dev','prod'),'Неверный профиль')
            self.home = APP / ('Trace Dev' if profile=='dev' else 'Trace')
            self.port = PROFILE_PORTS[profile]
            self.project = 'trace_'+profile
        else:
            require(profile=='test','Только временный профиль')
            self.home = Path(testroot)
            self.port = choose_test_port(PROFILE_PORTS.values())
            self.project = 'trace_test_'+secrets.token_hex(6)
        self.home.mkdir(mode=0o700,parents=True,exist_ok=True)
        self.active = self.home/'active.json'
        self.admin = self.home/'admin.secret'
        self.password = self.home/'app.secret'

    @contextlib.contextmanager
    def lock(self, shared=False):
        with open(self.home/'maintenance.lock', 'a', opener=regular_file) as f:
            fcntl.flock(f, (fcntl.LOCK_SH if shared else fcntl.LOCK_EX) | fcntl.LOCK_NB)
            yield

    def compose(self,*args,data=None,stdin=None,stdout=None,stderr=None,timeout=None):
        env = dict(os.environ,TRACE_PORT=str(self.port),TRACE_ADMIN_FILE=str(self.admin))
        if self.docker_host is not None:
            for key in ('DOCKER_CONTEXT', 'DOCKER_TLS', 'DOCKER_TLS_VERIFY', 'DOCKER_CERT_PATH',
                        'COMPOSE_ENV_FILES'):
                env.pop(key, None)
            env.update(DOCKER_HOST=self.docker_host, COMPOSE_DISABLE_ENV_FILE='1')
        cmd = ['docker','compose','--project-name',self.project,'-f',str(ROOT/'infra/compose.yaml'),*args]
        if timeout is None:
            timeout = COMPOSE_TIMEOUT
            if args[0] == 'up':
                timeout = 140  # Compose itself waits up to 120 seconds for PostgreSQL.
            elif args[:4] in (('exec', '-T', 'db', 'pg_dump'), ('exec', '-T', 'db', 'pg_restore')):
                timeout = 900
        with subprocess.Popen(cmd, env=env, start_new_session=True,
                              stdin=subprocess.PIPE if data is not None else stdin,
                              stdout=stdout if stdout is not None else subprocess.PIPE,
                              stderr=stderr) as process:
            try:
                output, errors = process.communicate(input=data, timeout=timeout)
            except subprocess.TimeoutExpired:
                # Compose plugins can keep the pipes open even after the CLI exits.
                with contextlib.suppress(ProcessLookupError):
                    os.killpg(process.pid, signal.SIGKILL)
                process.wait()
                raise ComposeTimeout('Docker Compose не ответил вовремя. Проверьте состояние базы перед повтором.') from None
            if process.returncode:
                raise subprocess.CalledProcessError(process.returncode, cmd, output=output, stderr=errors)
            return output

    def sql(self, stmt, db='postgres', admin=False, transaction=False, stderr=None, *, timeout=None):
        args = ['exec','-T','db','psql','-X','-qAt','-v','ON_ERROR_STOP=1','-U',
                'postgres' if admin else 'trace_app','-d',db]
        if transaction: args += ['-1']
        return self.compose(*args, '-f', '-', data=(stmt+'\n').encode(), stderr=stderr,
                            timeout=timeout).decode().strip()

    def state(self):
        try:
            obj = json.loads(read_limited(self.active, 1 << 20))
        except FileNotFoundError:
            raise ValueError(
                'Отсутствует active.json. При целом томе запустите up для диагностики '
                'и укажите проверенную базу в recover --database.'
            ) from None
        for name in [obj['database'],*obj['history']]:
            require(DATABASE_NAME.fullmatch(name),'Недопустимое имя БД')
        return obj

    def newdb(self):
        name='trace_'+secrets.token_hex(8)
        self.sql('CREATE DATABASE '+name+' WITH OWNER trace_app TEMPLATE template0;',admin=True)
        return name

    def verify_metadata(self, name, *, stderr=None):
        version = self.sql('SHOW server_version_num;',name,stderr=stderr)
        require(int(version)//10000==17,'Ожидался PostgreSQL 17')
        meta = self.sql(
            'SELECT singleton, product, schema_version, workspace_id FROM public.trace_meta;',
            name, stderr=stderr,
        )
        parts = meta.split('|')
        require(len(parts) == 4 and parts[:2] == ['t', 'Trace'] and parts[2].isdigit()
                and 1 <= int(parts[2]) <= len(self.registry) and WORKSPACE_ID.fullmatch(parts[3]),
                'Неверная схема или workspace')
        schema, workspace = int(parts[2]), parts[3]
        self.sql(' '.join(f'SELECT {columns} FROM public.{table} LIMIT 0;'
                          for table, columns in TABLE_COLUMNS.items()), name, stderr=stderr)
        storage_migrations.check_ledger(self, name, schema, stderr)
        if schema >= 2:
            verify_search = (storage_migrations.ROOT / 'verify_search.sql').read_text()
            require(self.sql(verify_search, name, stderr=stderr) == 't', 'Неполная схема поиска')
        if schema >= 3:
            verify_details = (storage_migrations.ROOT / 'verify_work_details.sql').read_text()
            require(self.sql(verify_details, name, stderr=stderr) == 't', 'Неполная схема рабочих данных')
        return schema, workspace

    def verify(self, name, *, stderr=None):
        return self.verify_metadata(name, stderr=stderr)[1]

    def databases(self):
        return self.sql(
            "SELECT datname FROM pg_database WHERE datname ~ '^trace_[0-9a-f]{16}$' ORDER BY datname;",
            admin=True,
        ).splitlines()

    def recover(self, name):
        require(DATABASE_NAME.fullmatch(name), 'Недопустимое имя БД')
        require(not os.path.lexists(self.active), 'active.json уже существует')
        self.check_secrets()
        require(name in self.databases(), 'Выбранная база отсутствует')
        try:
            workspace = self.verify(name, stderr=subprocess.DEVNULL)
        except subprocess.CalledProcessError:
            raise ValueError('Не удалось проверить схему выбранной базы') from None
        try:
            atomic(self.active, json.dumps(dict(database=name,history=[])), create_only=True)
        except FileExistsError:
            raise ValueError('active.json уже существует') from None
        return workspace

    def check_secrets(self):
        try:
            admin = read_limited(self.admin, 256).strip()
            password = read_limited(self.password, 256).strip()
        except FileNotFoundError:
            raise ValueError('Отсутствуют локальные секреты') from None
        require(admin and re.fullmatch('[a-f0-9]{64}', password), 'Неправильный формат секрета')
        return password

    def start(self):
        if not any(os.path.lexists(path) for path in (self.active, self.admin, self.password)):
            for path in [self.admin,self.password]:
                atomic(path,secrets.token_hex(32),create_only=True)
        pw = self.check_secrets()
        name = self.state()['database'] if os.path.lexists(self.active) else None
        self.compose('up','-d','--wait','--wait-timeout','120','db')
        if name:
            schema, _ = self.verify_metadata(name)
            if schema < len(self.registry):
                # The verified pre-migration snapshot is also the source of the
                # new candidate. Keep the original in history for rollback.
                snapshot = automatic_backup.save(self, atomic)
                self._restore(snapshot, active_snapshot=True)
            return
        existing = self.databases()
        if existing:
            for name in existing:
                try:
                    workspace = self.verify(name, stderr=subprocess.DEVNULL)
                except (ValueError, subprocess.CalledProcessError):
                    print(f'{name}: проверка базы не пройдена', file=sys.stderr)
                else:
                    print(f'{name}: workspace {workspace}', file=sys.stderr)
            raise ValueError('Есть базы без active.json. Укажите проверенную базу в recover --database.')
        if not self.sql("SELECT 1 FROM pg_roles WHERE rolname='trace_app';",admin=True):
            self.sql("CREATE ROLE trace_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD '"+pw+"';",admin=True)
        name=self.newdb()
        first = self.registry[0]
        self.sql(first[2] + '\n' + storage_migrations.CREATE_LEDGER + '\n' +
                 storage_migrations.record(*first[:2]), name, transaction=True, stderr=self.silent_errors)
        if len(self.registry) > 1:
            storage_migrations.migrate_candidate(self, name, 1)
        self.verify(name)
        atomic(self.active,json.dumps(dict(database=name,history=[])),create_only=True)

    def up(self):
        with contextlib.ExitStack() as stack:
            try:
                stack.enter_context(self.lock())
            except BlockingIOError:
                stack.enter_context(self.lock(shared=True))
                name = self.state()['database']
                self.check_secrets()
                if not self.compose('ps', '-a', '-q', 'db').strip():
                    raise BlockingIOError('Контейнер отсутствует, завершите Trace для db-up')
                self.compose('up', '-d', '--no-recreate', '--wait', '--wait-timeout', '120', 'db')
                schema, _ = self.verify_metadata(name)
                if schema < len(self.registry):
                    raise BlockingIOError('Для обновления схемы закройте Trace и повторите db-up')
            else:
                self.start()

    def export(self,folder, *, automatic=False):
        name=self.state()['database']
        schema, workspace = self.verify_metadata(name)
        folder=Path(folder).expanduser().resolve()
        folder.mkdir(parents=True,exist_ok=True,mode=0o700)
        with tempfile.TemporaryDirectory(dir=folder) as temp:
            dump=Path(temp)/'db'
            with open(dump, 'xb', opener=regular_file) as dest:
                self.compose('exec','-T','db','pg_dump','-U','trace_app','-d',name,
                             '--format=custom','--no-owner','--no-acl',stdout=dest)
            archive=Path(temp)/'bundle'
            pack(dump,archive,workspace,schema=schema)
            dump.unlink()
            unpack(archive,dump,max_schema=len(self.registry))
            with open(archive, 'rb', opener=regular_file) as f: os.fsync(f.fileno())
            stamp=datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%d-%H%M%SZ')
            prefix = 'Trace-Auto-' if automatic else 'Trace-'
            result=folder/(prefix+stamp+'-'+secrets.token_hex(8)+'.tracebackup')
            os.rename(archive,result)
            return result

    def restore(self,source):
        with self.lock():
            self._restore(source)

    def _restore(self,source, *, active_snapshot=False):
        old=self.state()
        with tempfile.TemporaryDirectory(dir=self.home) as temp:
            dump=Path(temp)/'db'
            m=unpack(source,dump,max_schema=len(self.registry))
            with open(dump, 'rb', opener=regular_file) as f, open(os.devnull,'wb') as sink:
                self.compose('exec','-T','db','pg_restore','--list',stdin=f,stdout=sink,stderr=self.silent_errors)
            if active_snapshot:
                require((m['schema'], m['workspace']) == self.verify_metadata(old['database']),
                        'Копия не соответствует активной базе')
            elif m['schema'] < len(self.registry):
                automatic_backup.save(self, atomic)
            new=self.newdb()
            try:
                with open(dump, 'rb', opener=regular_file) as f:
                    self.compose('exec','-T','db','pg_restore','-U','trace_app','-d',new,
                         '--exit-on-error','--single-transaction','--no-owner','--no-acl',stdin=f,stderr=self.silent_errors)
                schema, workspace = self.verify_metadata(new, stderr=self.silent_errors)
                require((schema, workspace) == (m['schema'], m['workspace']), 'Схема или workspace не совпадает')
                storage_migrations.migrate_candidate(self, new, schema)
                require(self.verify_metadata(new, stderr=self.silent_errors) == (len(self.registry), workspace),
                        'Не удалось подтвердить миграцию кандидата')
            except Exception:
                print('Импорт не активирован. Кандидат для диагностики: '+new,file=sys.stderr)
                raise
            atomic(self.active,json.dumps(dict(database=new,history=[old['database'],*old['history']])))

    def rollback(self):
        state=self.state()
        require(state['history'],'Нет предыдущей базы')
        prev=state['history'][0]
        self.verify(prev)
        atomic(self.active,json.dumps(dict(database=prev,history=state['history'][1:])))

    def dispose_test(self):
        require(re.fullmatch(r'trace_test_[0-9a-f]{12}',self.project),'Удалять можно только тестовый проект')
        self.compose('down','--volumes','--remove-orphans')

def main(argv=None, *, cluster_factory=Cluster):
    parser=argparse.ArgumentParser()
    parser.add_argument('action',choices=['up','stop','status','backup','restore','rollback','recover'])
    parser.add_argument('--profile',choices=['dev','prod'],default='dev')
    parser.add_argument('--file',type=Path)
    parser.add_argument('--out',type=Path)
    parser.add_argument('--database', help='явный ID существующей БД для recover')
    a=parser.parse_args(argv)
    if (a.action == 'recover') != (a.database is not None):
        parser.error('--database обязателен для recover и допустим только с ним')
    endpoint = local_docker()
    c=cluster_factory(a.profile)
    c.docker_host = endpoint
    if a.action=='up':
        c.up()
        return
    if a.action=='restore':
        require(a.file and a.file.is_file(),'Нужен --file')
        c.restore(a.file)
        return
    with c.lock(a.action in ('backup','status')):
        if a.action=='stop': c.compose('stop','db')
        elif a.action=='status': print(c.verify(c.state()['database']))
        elif a.action=='backup': print(c.export(a.out or c.home/'Backups'))
        elif a.action=='rollback': c.rollback()
        elif a.action=='recover': print(c.recover(a.database))
if __name__=='__main__':
    os.umask(0o077)
    try: main()
    except BlockingIOError: sys.exit('BUSY: Завершите Trace для обслуживания базы')
    except Exception as e: sys.exit(str(e))
