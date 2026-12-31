#!/usr/bin/env python3
"""Prepare and apply a local Obsidian import using the Trace storage profile."""

import argparse
import contextlib
import copy
import csv
import hashlib
import io
import json
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import uuid

from db import Cluster, DockerUnavailable, ROOT, SCHEMA, local_docker as profile_docker
from obsidian_vault import build_plan, scan

SQL = Path(__file__).with_name('import.sql')
TABLES = ('people', 'projects', 'entries', 'participants', 'attachments')
MAX_MAP = 1024 * 1024
COPY = b"\\copy incoming FROM PSTDIN WITH (FORMAT csv, ENCODING 'UTF8')\n"
WRITE = b'-- TRACE_IMPORT_WRITE\n'
DOCKER_ENV_LOCK = threading.Lock()


class ImportFailure(ValueError):
    pass


class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise ImportFailure('Неверные параметры. См. --help.')


def canonical(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(',', ':')).encode('utf-8')


def read_map(path):
    if path is None:
        return {}
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, 'rb') as file:
            if not stat.S_ISREG(os.fstat(file.fileno()).st_mode):
                raise ValueError
            data = file.read(MAX_MAP + 1)
        if len(data) > MAX_MAP:
            raise ValueError

        def unique_pairs(pairs):
            result = dict(pairs)
            if len(result) != len(pairs):
                raise ValueError
            return result

        mapping = json.loads(data.decode('utf-8'), object_pairs_hook=unique_pairs)
        if not isinstance(mapping, dict):
            raise ValueError
        return {key: str(uuid.UUID(value)) for key, value in mapping.items()}
    except (AttributeError, OSError, TypeError, ValueError):
        raise ImportFailure('Неверная карта UUID.') from None


def local_docker():
    try:
        return profile_docker()
    except DockerUnavailable:
        raise ImportFailure('Локальный Docker недоступен.') from None
    except ValueError:
        raise ImportFailure('Для импорта нужен локальный Unix-контекст Docker.') from None


@contextlib.contextmanager
def docker_context():
    # Cluster invokes Docker several times. Keep those subprocesses on the
    # verified socket even if someone switches the active context meanwhile.
    with DOCKER_ENV_LOCK:
        endpoint = local_docker()
        original = {key: os.environ.pop(key, None) for key in ('DOCKER_HOST', 'DOCKER_CONTEXT')}
        os.environ['DOCKER_HOST'] = endpoint
        try:
            yield endpoint
        finally:
            del os.environ['DOCKER_HOST']
            os.environ.update({key: value for key, value in original.items() if value is not None})


def run_docker(command, *, timeout, env, data=None, stdin=None, stdout=None):
    with subprocess.Popen(
        command, env=env, start_new_session=True,
        stdin=subprocess.PIPE if data is not None else stdin,
        stdout=subprocess.PIPE if stdout is None else stdout, stderr=subprocess.DEVNULL,
    ) as process:
        try:
            output, _ = process.communicate(input=data, timeout=timeout)
        except subprocess.TimeoutExpired:
            # Docker may spawn a Compose plugin that inherits the pipes.
            with contextlib.suppress(ProcessLookupError):
                os.killpg(process.pid, signal.SIGKILL)
            process.wait()
            raise ImportFailure('Истекло время ожидания локального Docker.') from None
        if process.returncode:
            raise subprocess.CalledProcessError(process.returncode, command)
        return output


def bounded_cluster(cluster):
    # Keep existing schema verification and export, with timeouts even for
    # their separate sessions when an external SQL client holds a table lock.
    limited = copy.copy(cluster)

    def compose(command, tty, service, *args, data=None, stdin=None, stdout=None, stderr=None, timeout=None):
        limit = 900 if 'trace_cli=1' in args else 600 if args[0] == 'pg_dump' else 15
        timeout = limit if timeout is None else min(timeout, limit)
        return run_docker(
            ['docker', 'compose', '--project-name', cluster.project, '-f', str(ROOT / 'infra/compose.yaml'),
             command, tty, '-e', 'PGOPTIONS=-c lock_timeout=5s -c statement_timeout=120s', service, *args],
            timeout=timeout, env=dict(os.environ, TRACE_PORT=str(cluster.port), TRACE_ADMIN_FILE=str(cluster.admin)),
            data=data, stdin=stdin, stdout=stdout,
        )

    limited.compose = compose
    return limited


def csv_rows(plan):
    # The protocol has one CSV record per row. JSON escapes embedded newlines,
    # so a source line can never become a psql command or end-of-copy marker.
    buffer = io.StringIO(newline='')
    writer = csv.writer(buffer, lineterminator='\n')
    for table in TABLES:
        for row in plan[table]:
            if table == 'attachments':
                row = dict(row, content='\\x' + row['content'].hex())
            writer.writerow((table, canonical(row).decode('utf-8')))
            yield buffer.getvalue().encode('utf-8')
            buffer.seek(0)
            buffer.truncate()


def backup(cluster, folder):
    try:
        folder = folder.expanduser().resolve()
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='.trace-import-', dir=folder) as staging:
            archive = cluster.export(staging)
            archive.chmod(0o600)
            os.link(archive, folder / archive.name)
            fd = os.open(folder, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(fd)
            finally:
                os.close(fd)
    except (OSError, ValueError, subprocess.SubprocessError):
        raise ImportFailure('Резервная копия перед применением не сохранена.') from None


def read_changes(output):
    line = output.readline(4096)
    try:
        changes = json.loads(line)
        if set(changes) != set(TABLES) or any(
            set(counts) != {'new', 'repeated', 'conflict'}
            or any(type(n) is not int or n < 0 for n in counts.values())
            for counts in changes.values()
        ):
            raise ValueError
    except (AttributeError, TypeError, ValueError):
        raise ImportFailure('PostgreSQL отклонил проверку партии импорта.') from None
    return changes


def transact(cluster, database, workspace, sql, rows, approve):
    """Run the SQL and let approve decide while locks are held in PostgreSQL."""
    checks, writes = sql.split(WRITE)
    prefix, suffix = checks.split(COPY)
    with contextlib.ExitStack() as stack:
        input_fd, write_fd = os.pipe()
        output_fd, read_fd = os.pipe()
        stdin = stack.enter_context(os.fdopen(input_fd, 'rb', buffering=0))
        source = stack.enter_context(os.fdopen(write_fd, 'wb'))
        stdout = stack.enter_context(os.fdopen(read_fd, 'wb', buffering=0))
        output = stack.enter_context(os.fdopen(output_fd, 'rb', buffering=0))
        failures = []

        def psql():
            try:
                cluster.compose(
                    'exec', '-T', 'db', 'psql', '-X', '-qAt', '-U', 'postgres', '-d', database,
                    '-v', 'ON_ERROR_STOP=1', '-v', 'trace_cli=1',
                    '-v', f'trace_database={database}', '-v', f'trace_workspace={workspace}',
                    '-f', '-', stdin=stdin, stdout=stdout, stderr=subprocess.DEVNULL,
                )
            except (ImportFailure, OSError, subprocess.SubprocessError) as error:
                failures.append(error)
            finally:
                stdin.close()
                stdout.close()

        worker = threading.Thread(target=psql)
        worker.start()
        try:
            # PSTDIN reads the following records from the same pipe. The marker
            # ends COPY and returns control to the fixed SQL suffix.
            source.write(prefix)
            source.write(COPY)
            for row in rows:
                source.write(row)
            source.write(b'\\.\n')
            source.write(suffix)
            source.flush()
            changes = read_changes(output)
            applied = approve(changes)
            if applied:
                if any(counts['new'] for counts in changes.values()):
                    source.write(writes)
                source.write(b'COMMIT;\n')
            else:
                source.write(b'ROLLBACK;\n')
            source.flush()
        except (BrokenPipeError, ImportFailure):
            with contextlib.suppress(BrokenPipeError):
                source.close()
            worker.join()
            if failures and isinstance(failures[0], ImportFailure):
                raise failures[0] from None
            raise
        finally:
            with contextlib.suppress(BrokenPipeError):
                source.close()
            worker.join()
        if failures:
            raise ImportFailure('PostgreSQL завершил транзакцию с ошибкой.')
        return changes, applied


def main(argv=None, *, cluster_factory=Cluster, app_scope=None):
    parser = Parser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--vault', type=Path, required=True, help='локальный каталог Obsidian')
    parser.add_argument('--scan', action='store_true', help='сводка файлов без обращения к базе')
    parser.add_argument('--source-id', help='постоянный идентификатор источника')
    parser.add_argument('--profile', choices=('dev', 'prod'), default='dev')
    parser.add_argument('--timezone')
    parser.add_argument('--include-tasks', action='store_true')
    parser.add_argument('--action-sections-only', action='store_true', help='задачи только из разделов действий')
    parser.add_argument('--include-attachments', action='store_true')
    parser.add_argument('--include-orphans', action='store_true', help='непривязанные вложения отдельными личными записями')
    parser.add_argument('--create-catalogs', action='store_true')
    parser.add_argument('--shared', action='append', default=[], help='явно разрешённый относительный путь')
    parser.add_argument('--people-map', type=Path)
    parser.add_argument('--projects-map', type=Path)
    parser.add_argument('--backup-dir', type=Path)
    parser.add_argument('--apply', metavar='FINGERPRINT')
    args = parser.parse_args(argv)
    if args.scan and (args.apply is not None or args.backup_dir):
        raise ImportFailure('Резервная копия и применение недоступны при --scan.')
    if not args.scan and (not args.source_id or not args.source_id.strip()):
        raise ImportFailure('Для плана нужен постоянный --source-id.')
    if args.apply is not None and not re.fullmatch(r'[a-f0-9]{64}', args.apply):
        raise ImportFailure('Неверный отпечаток плана.')
    if args.action_sections_only and not args.include_tasks:
        raise ImportFailure('--action-sections-only требует --include-tasks.')
    if args.include_orphans and not args.include_attachments:
        raise ImportFailure('--include-orphans требует --include-attachments.')

    options = dict(
        include_tasks=args.include_tasks,
        include_attachments=args.include_attachments,
        create_catalogs=args.create_catalogs,
        timezone=args.timezone,
        shared=tuple(sorted(set(args.shared))),
        people_map=read_map(args.people_map),
        projects_map=read_map(args.projects_map),
    )
    if args.action_sections_only:
        options['action_sections_only'] = True
    if args.include_orphans:
        options['include_orphans'] = True
    if args.scan and not args.source_id and not any(options.values()):
        return scan(args.vault)
    plan = build_plan(args.vault, args.source_id or 'offline-inventory', **options)
    report = dict(plan['report'])
    report.pop('source_digest', None)
    if args.scan:
        return report
    sql = SQL.read_bytes()
    with contextlib.ExitStack() as stack:
        cluster = cluster_factory(args.profile)
        if getattr(cluster, 'native_bin', None):
            endpoint = 'native'
            # The app's import helper holds the engine lock and shares only
            # this maintenance lock with its own psql subprocesses.
            stack.enter_context(cluster.lock(shared=True))
        else:
            endpoint = stack.enter_context(docker_context())
            cluster = bounded_cluster(cluster)
            stack.enter_context(cluster.lock())
        database = cluster.state()['database']
        schema, workspace = cluster.verify_metadata(database, stderr=subprocess.DEVNULL)
        if schema != SCHEMA:
            raise ImportFailure(f'Для импорта нужна схема Trace {SCHEMA}.')
        if app_scope is not None and app_scope != (workspace, database):
            raise ImportFailure('Рабочая база изменилась. Откройте импорт заново.')
        fingerprint_hash = hashlib.sha256(canonical({
            'version': 1, 'schema': schema, 'profile': args.profile, 'database': database,
            'workspace': workspace, 'endpoint': endpoint, 'source': args.source_id, 'options': options,
            'report': plan['report'], 'source_digest': plan.get('source_digest'),
            'sql': hashlib.sha256(sql).hexdigest(),
        }))
        for row in csv_rows(plan):
            fingerprint_hash.update(row)
        fingerprint = fingerprint_hash.hexdigest()
        if app_scope is None and args.apply is not None and args.apply != fingerprint:
            raise ImportFailure('Отпечаток не совпадает с источником или текущей базой. Повторите предпросмотр.')

        def approve(changes):
            nonlocal fingerprint
            if app_scope is not None:
                # Bind the GUI approval to the counts returned under the SQL locks.
                fingerprint = hashlib.sha256(canonical([fingerprint, changes])).hexdigest()
                if args.apply is not None and args.apply != fingerprint:
                    raise ImportFailure('Источник или база изменились. Повторите предпросмотр.')
            if args.apply is None or any(counts['conflict'] for counts in changes.values()):
                return False
            if app_scope is not None and not any(counts['new'] for counts in changes.values()):
                return False
            if any(counts['new'] for counts in changes.values()):
                backup(cluster, args.backup_dir or cluster.home / 'Backups')
            return True

        changes, applied = transact(cluster, database, workspace, sql, csv_rows(plan), approve)
    if any(counts['conflict'] for counts in changes.values()):
        fingerprint = None
    return {'fingerprint': fingerprint, 'report': report, 'changes': changes, 'applied': applied}


def run_cli(argv=None, *, cluster_factory=Cluster):
    try:
        result = main(argv, cluster_factory=cluster_factory)
    except BlockingIOError:
        print('BUSY: завершите Trace для обслуживания базы.', file=sys.stderr)
        return 1
    except ImportFailure as error:
        print(error, file=sys.stderr)
        return 1
    except Exception:
        # Neither parser details nor subprocess diagnostics may contain source
        # text, absolute vault paths, or local database credentials.
        print('Импорт прерван. Проверьте источник, параметры и локальный профиль.', file=sys.stderr)
        return 1
    print(json.dumps(result, ensure_ascii=False, sort_keys=True))
    return int(bool(argv_apply(argv)) and not result.get('applied'))


def argv_apply(argv):
    return any(arg == '--apply' or arg.startswith('--apply=') for arg in (sys.argv[1:] if argv is None else argv))


if __name__ == '__main__':
    os.umask(0o077)
    sys.exit(run_cli())
