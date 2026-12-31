#!/usr/bin/env python3
"""Single JSON request on stdin from Trace. Run with python3 -I -B."""
import contextlib
from datetime import date
import io
import json
import os
from pathlib import Path
import plistlib
import re
import sys
import subprocess
import tempfile

SCRIPTS = Path(__file__).resolve().parent
CONTENTS = SCRIPTS.parents[2]
HELPER = CONTENTS / 'Helpers/trace-core'
sys.path.insert(0, str(SCRIPTS))

import db
import meeting_import as meeting
import obsidian_import as obsidian


def check(condition, message='Неверные параметры импорта.'):
    if not condition:
        raise meeting.ImportError(message)


def profile():
    check(sys.argv[1:] in ([], ['--test']))
    test = sys.argv[1:] == ['--test']
    check(SCRIPTS == CONTENTS / 'Resources/ImportKit/scripts'
          and CONTENTS.name == 'Contents' and CONTENTS.parent.suffix == '.app'
          and HELPER.resolve() == HELPER and HELPER.is_file())
    with (CONTENTS / 'Info.plist').open('rb') as stream:
        identifier = plistlib.load(stream)['CFBundleIdentifier']
    check(identifier == ('local.trace.smoke' if test else 'local.trace'),
          'Неверный профиль приложения.')
    if not test:
        check(not any(key.startswith('TRACE_TEST_') for key in os.environ))
        return 'prod'
    home_path = Path(os.environ['TRACE_TEST_HOME'])
    temp = Path(os.environ['TMPDIR'])
    check(home_path.is_absolute() and temp.is_absolute() and not home_path.is_symlink())
    home = home_path.resolve(strict=True)
    port = int(os.environ['TRACE_TEST_PORT'])
    project = os.environ['TRACE_TEST_PROJECT']
    root = home.parent
    check(root.parent == temp.resolve(strict=True)
          and root.name.startswith('trace-core-test-')
          and all(directory.stat().st_mode & 0o077 == 0 for directory in (root, home))
          and 1024 <= port <= 65535 and port not in db.PROFILE_PORTS.values()
          and re.fullmatch('trace_test_[a-f0-9]{12}', project))
    marker = home / '.trace-test'
    check(not marker.is_symlink() and marker.is_file() and marker.stat().st_size <= 64
          and marker.read_text() == f'Trace test profile\n{port}\n')
    return 'test'


def cluster_for(name):
    if name == 'prod':
        return db.Cluster(name)
    cluster = db.Cluster(name, Path(os.environ['TRACE_TEST_HOME']).resolve(strict=True))
    cluster.port = int(os.environ['TRACE_TEST_PORT'])
    cluster.project = os.environ['TRACE_TEST_PROJECT']
    return cluster


@contextlib.contextmanager
def isolated_compose(name):
    # A smoke fixture has an empty Docker configuration. Expose only the
    # installed Compose plugin, without loading the operator's Docker settings.
    plugin = Path('/Applications/Docker.app/Contents/Resources/cli-plugins/docker-compose')
    if name != 'test' or not plugin.is_file():
        yield
        return
    with tempfile.TemporaryDirectory(dir=os.environ['TMPDIR'], prefix='trace-compose-') as folder:
        plugins = Path(folder) / 'cli-plugins'
        plugins.mkdir()
        (plugins / 'docker-compose').symlink_to(plugin)
        previous = os.environ.get('DOCKER_CONFIG')
        os.environ['DOCKER_CONFIG'] = folder
        try:
            yield
        finally:
            if previous is None:
                del os.environ['DOCKER_CONFIG']
            else:
                os.environ['DOCKER_CONFIG'] = previous


def check_request(data):
    check(isinstance(data, dict))
    kind = data['kind']
    if kind in ('start', 'peer'):
        check(set(data) == {'kind'})
        return
    common = {'kind', 'workspace', 'database'}
    check(db.WORKSPACE_ID.fullmatch(data['workspace']) and db.DATABASE_NAME.fullmatch(data['database']))
    if kind == 'projects':
        check(set(data) == common)
        return
    check(kind in ('summary', 'obsidian'))
    common |= {'sourceId', 'fingerprint'}
    source_id = data['sourceId']
    check(source_id.strip() == source_id and 0 < len(source_id.encode()) <= 512
          and all(ord(char) >= 32 for char in source_id))
    if 'fingerprint' in data:
        check(re.fullmatch('[a-f0-9]{64}', data['fingerprint']))
    if kind == 'summary':
        check(data.keys() <= common | {'project', 'source', 'private', 'createMissing',
                                      'timeZone', 'aliases', 'owners', 'choices', 'meetingDate'})
        if 'meetingDate' in data:
            value = data['meetingDate']
            check(isinstance(value, str) and re.fullmatch(r'[0-9]{4}-[0-9]{2}-[0-9]{2}', value))
            try:
                date.fromisoformat(value)
            except ValueError:
                raise meeting.ImportError('Укажите существующую дату встречи.') from None
        check(data['project'] == '' or meeting.UUID.fullmatch(data['project']))
        for key in ('aliases', 'owners', 'choices'):
            check(isinstance(data.get(key, {}), dict)
                  and all(isinstance(value, str) for value in data.get(key, {}).values()))
        for line, choice in data.get('choices', {}).items():
            check(re.fullmatch('[1-9][0-9]{0,4}', line) and (choice in {'skip', 'create'}
                  or choice.startswith('update:') and meeting.UUID.fullmatch(choice[7:])))
        flags = ('private', 'createMissing')
    else:
        check(data.keys() <= common | {'vault', 'tasks', 'attachments', 'catalogs'})
        check(Path(data['vault']).is_absolute())
        flags = ('tasks', 'attachments', 'catalogs')
    check(all(type(data[flag]) is bool for flag in flags))


def summary(client, data, health):
    private = data['private']
    argv = ['--profile', health['profile'], '--project', data['project'],
            '--input', '-', '--source-id=' + data['sourceId'], '--private' if private else '--shared']
    if data['createMissing']:
        argv.append('--create-missing')
    if data.get('timeZone'):
        argv.append('--time-zone=' + data['timeZone'])
    for key, flag in [('aliases', '--alias'), ('owners', '--owner')]:
        argv.extend(f'{flag}={name}={value}' for name, value in data.get(key, {}).items())
    args = meeting.parser((health['profile'],)).parse_args(argv)
    aliases, zone, overrides = meeting.options(args, allow_auto=True)
    source = meeting.read_source('-', stream=io.BytesIO(data['source'].encode()))
    rows = list(meeting.sections(source, assisted=True))
    projects = client.pages('projects.list')
    if args.project:
        project, project_issue = meeting.select_project(projects, args.project), None
    else:
        project, project_issue = meeting.detect_project(projects, rows)
    people = list(client.pages('people.list', includeArchived=True))
    plan = meeting.build_plan(source, args.source_id, args.profile, health, project, people,
                              aliases, private, args.create_missing, zone, owner_overrides=overrides,
                              assisted_rows=rows, meeting_date=date.fromisoformat(data['meetingDate']) if 'meetingDate' in data else None)
    meeting.compare_summary(client, plan, data.get('choices', {}), project_issue)
    meeting.check_preview(client, plan)
    if 'fingerprint' in data:
        check(plan['status'] == 'preview' and data['fingerprint'] == plan['fingerprint'],
              'План изменился или требует уточнений. Повторите предпросмотр.')
        meeting.apply_plan(client, plan)
        plan['status'] = 'applied'
    names = {person['id']: person['name'] for person in plan['people']}
    pending = {person['id'] for person in plan['pendingPeople']}
    lines = [(f"Проект «{project['title']}» · " if project else '') +
             ('Личная встреча' if private else 'Общая встреча')]
    for person in plan['attendees']:
        candidates = [names.get(key, person['name']) for key in person['candidates']]
        label = ', '.join(candidates) or person['name']
        if person['status'] == 'will_create' and person['candidates'][0] in pending:
            label += ' · новая общая карточка'
        lines.append(f"Участник · {label}")
    for action in plan['actions']:
        owner = names.get(action.get('ownerId'), 'Я' if action['status'] == 'self' else 'Уточните исполнителя')
        choice = action.get('choice', '')
        label = 'Пропустить · ' if choice == 'skip' else 'Обновить срок · ' if choice.startswith('update:') else ''
        lines.append(f"Строка {action['line']} · {label}{action['body']} → {owner} {action.get('dueAt', '')}".strip())
    lines.extend((f"Строка {issue['line']} · " if issue['line'] else '') + issue['message']
                 for issue in plan['issues'])
    return dict(status=plan['status'], fingerprint=plan['fingerprint'], lines=lines, plan=plan)


def native_cluster(name):
    # The signed helper keeps this cluster running and owns its engine lock
    # for the entire import. There is no Docker fallback for native data.
    cluster = cluster_for(name)
    cluster.home = cluster.home / 'Native'
    cluster.active = cluster.home / 'active.json'
    cluster.admin = cluster.home / 'admin.secret'
    cluster.password = cluster.home / 'app.secret'
    cluster.port = int(db.read_limited(cluster.home / 'port', 8))
    check(1024 <= cluster.port <= 65535)
    cluster.native_bin = CONTENTS / 'Resources/Postgres/bin'
    return cluster


def start_peer(name):
    check(name == 'prod')
    with obsidian.docker_context() as endpoint:
        # Never create a profile or credentials when the engine is absent.
        subprocess.run(['docker', '--host', endpoint, 'info', '--format', '{{.ServerVersion}}'],
                       check=True, stdout=subprocess.DEVNULL, timeout=6)
        peer = cluster_for(name)
        peer.docker_host = endpoint
        peer.up()
    return dict(status='applied')


def vault(data, name, *, native=False):
    argv = ['--profile', 'prod', '--vault=' + data['vault'], '--source-id=' + data['sourceId']]
    for key, option in [('tasks', '--include-tasks'), ('attachments', '--include-attachments'),
                        ('catalogs', '--create-catalogs')]:
        if data[key]:
            argv.append(option)
    if 'fingerprint' in data:
        argv.extend(['--apply', data['fingerprint']])
    result = obsidian.main(argv, cluster_factory=lambda _: native_cluster(name) if native else cluster_for(name),
                           app_scope=(data['workspace'], data['database']))
    changes = result['changes']
    lines = ['Записи и вложения остаются личными.']
    for table, label in [('entries', 'Записи'), ('attachments', 'Вложения'), ('people', 'Люди'),
                         ('projects', 'Проекты'), ('participants', 'Связи с участниками')]:
        counts = changes[table]
        lines.append(f"{label} · новых {counts['new']} · повторов {counts['repeated']} · конфликтов {counts['conflict']}")
    report = result['report']
    lines.append(f"Файлов Markdown · {report.get('markdown_files', 0)}")
    for key, label in [('invalid_utf8', 'Неверная кодировка'), ('invalid_nul', 'Нулевые байты'),
                       ('empty_pages', 'Пустые страницы'), ('unreadable_markdown', 'Недоступные страницы'),
                       ('ambiguous_project', 'Неоднозначные проекты'), ('ambiguous_parent', 'Неоднозначные связи'),
                       ('invalid_date', 'Неверные даты'), ('invalid_attachment_type', 'Неверный тип вложения'),
                       ('invalid_attachment_size', 'Неверный размер вложения'),
                       ('unreadable_attachment', 'Недоступные вложения'), ('unsupported_attachment', 'Неподдерживаемые вложения')]:
        if report.get(key):
            lines.append(f'{label} · {report[key]}')
    if result['applied']:
        status = 'applied'
    elif result['fingerprint'] is None:
        lines.append('Конфликт с существующими данными. Проверьте источник и повторите предпросмотр.')
        status = 'blocked'
    elif not any(row['new'] for row in changes.values()):
        lines.append('Нет новых данных для импорта.')
        status = 'blocked'
        result['fingerprint'] = None
    else:
        status = 'preview'
    return dict(result, status=status, lines=lines)


def run(data):
    check_request(data)
    name = profile()
    kind = data['kind']
    # Even a mismatched helper in a test bundle must only see a temporary home.
    env = None
    if name == 'test':
        home = str(Path(os.environ['TRACE_TEST_HOME']).resolve(strict=True))
        env = dict(os.environ, HOME=home, CFFIXED_USER_HOME=home)
    if kind == 'peer':
        return start_peer(name)
    native = name == 'prod' or os.environ.get('TRACE_TEST_NATIVE') == '1'
    if native:
        env = dict(env or os.environ, TRACE_IMPORT_SESSION='1')
    with meeting.helper(HELPER, env) as client:
        hello = client.request('hello')
        check(hello.get('profile') == name and hello.get('protocol') == 1,
              'Профиль ядра не совпадает с приложением.')
        if kind != 'start':
            health = meeting.checked_health(client, name)
            check(health['workspace'] == data['workspace'] and health['database'] == data['database'],
                  'Рабочая база изменилась. Откройте импорт заново.')
            if kind == 'projects':
                result = dict(status='preview', projects=[dict(id=p['id'], title=p['title'])
                                                          for p in client.pages('projects.list')])
            elif kind == 'summary':
                result = summary(client, data, health)
            elif native and kind == 'obsidian':
                result = vault(data, name, native=True)
    if kind == 'start':
        with isolated_compose(name), obsidian.docker_context():
            cluster_for(name).up()
        with meeting.helper(HELPER, env) as client:
            meeting.checked_health(client, name)
        return dict(status='applied')
    if kind == 'obsidian' and not native:
        with isolated_compose(name):
            result = vault(data, name)
    return dict(result, workspace=health['workspace'], database=health['database'])


def main():
    os.umask(0o077)
    # Compose inherits stderr. The application receives only the JSON result.
    with open(os.devnull, 'wb') as sink:
        os.dup2(sink.fileno(), sys.stderr.fileno())
    try:
        raw = sys.stdin.buffer.read(256 * 1024 + 1)
        check(len(raw) <= 256 * 1024)
        result = run(json.loads(raw, object_pairs_hook=db.unique_object))
    except (meeting.ImportError, obsidian.ImportFailure, db.ComposeTimeout) as error:
        result = dict(status='error', message=str(error))
    except BlockingIOError:
        result = dict(status='error', message='База занята. Закройте другие экземпляры Trace и повторите.')
    except (Exception, SystemExit):
        result = dict(status='error', message='Не удалось завершить операцию. Проверьте источник, профиль и свободное место. Перед повтором проверьте данные.')
    print(json.dumps(result, ensure_ascii=False))


if __name__ == '__main__':
    main()
