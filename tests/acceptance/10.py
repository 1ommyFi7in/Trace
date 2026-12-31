#!/usr/bin/env python3
"""Unpack and launch the release, then exercise the UI on two disposable volumes."""
import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import runpy
import selectors
import shutil
import subprocess
import sys
import tempfile
import time
import zipfile

ROOT = Path(__file__).resolve().parents[2]
SYSTEM_PATH = '/usr/bin:/bin:/usr/sbin:/sbin'
IMPORT_KIT = {
    'infra/compose.yaml', 'backend/migrations/registry.json', 'backend/migrations/001_init.sql',
    'backend/migrations/002_search.sql',
    'backend/migrations/003_work_details.sql',
    'backend/migrations/verify_search.sql',
    'backend/migrations/verify_work_details.sql',
    'scripts/trace_backup.py',
    'scripts/db.py', 'scripts/automatic_backup.py', 'scripts/storage_migrations.py',
    'scripts/meeting_deadlines.py', 'scripts/meeting_speech.py',
    'scripts/meeting_import.py', 'scripts/obsidian_import.py', 'scripts/obsidian_vault.py',
    'scripts/import.sql', 'scripts/app_import.py',
}
PG_BINARIES = {
    'bin/initdb', 'bin/postgres', 'bin/pg_ctl', 'bin/pg_dump', 'bin/pg_restore', 'bin/psql',
    'bin/pg_isready', 'bin/createdb', 'bin/dropdb', 'lib/libpq.5.dylib',
    'lib/postgresql/plpgsql.dylib', 'lib/postgresql/dict_snowball.dylib', 'lib/postgresql/pg_trgm.dylib',
}
PG_DATA = {
    'postgres.bki', 'pg_hba.conf.sample', 'pg_ident.conf.sample', 'postgresql.conf.sample',
    'snowball_create.sql', 'information_schema.sql', 'sql_features.txt', 'system_constraints.sql',
    'system_functions.sql', 'system_views.sql', 'timezonesets/Default',
    'extension/plpgsql.control', 'extension/plpgsql--1.0.sql', 'extension/pg_trgm.control',
    'extension/pg_trgm--1.3.sql', 'extension/pg_trgm--1.3--1.4.sql',
    'extension/pg_trgm--1.4--1.5.sql', 'extension/pg_trgm--1.5--1.6.sql',
} | {f'tsearch_data/{word}.stop' for word in (
    'danish', 'dutch', 'english', 'finnish', 'french', 'german', 'hungarian', 'italian',
    'nepali', 'norwegian', 'portuguese', 'russian', 'spanish', 'swedish', 'turkish',
)}
PG_FILES = PG_BINARIES | {'COPYRIGHT'} | {f'share/postgresql/{name}' for name in PG_DATA}
EXPECTED = {
    'README.md', 'Trace.app/Contents/Info.plist',
    'Trace.app/Contents/MacOS/Trace', 'Trace.app/Contents/Helpers/trace-core',
    'Trace.app/Contents/_CodeSignature/CodeResources',
    'Trace.app/Contents/Resources/Trace.icns',
} | {f'Trace.app/Contents/Resources/ImportKit/{name}' for name in IMPORT_KIT} | {
    f'Trace.app/Contents/Resources/Postgres/{name}' for name in PG_FILES
}

ui_support = runpy.run_path(str(ROOT / 'tests/acceptance/03.py'))
require, exited, png = (ui_support[name] for name in ('require', 'child_exited', 'check_png'))


def local_docker():
    host = os.environ.get('DOCKER_HOST')
    if os.environ.get('DOCKER_CONTEXT') or not host:
        host = subprocess.check_output(
            ['docker', 'context', 'inspect', '--format', '{{(index .Endpoints "docker").Host}}'],
            text=True, timeout=8,
        ).strip()
    require(host.startswith('unix:///'), 'Приёмка управляет только локальным Docker')
    return host


def check_app_icon(app):
    contents = app / 'Contents'
    plist = plistlib.loads((contents / 'Info.plist').read_bytes())
    require(plist.get('CFBundleIconFile') == 'Trace.icns', 'Info.plist не указывает иконку Trace')
    icon = contents / 'Resources/Trace.icns'
    require(icon.is_file() and not icon.is_symlink(), 'В комплекте нет ресурса Trace.icns')
    with tempfile.TemporaryDirectory(prefix='trace-app-icon-') as temporary:
        iconset = Path(temporary) / 'Trace.iconset'
        subprocess.run(['/usr/bin/iconutil', '-c', 'iconset', icon, '-o', iconset], check=True, timeout=15)
        expected = {
            f'icon_{size}x{size}{suffix}.png': size * scale
            for size in (16, 32, 128, 256, 512)
            for suffix, scale in (('', 1), ('@2x', 2))
        }
        require({item.name for item in iconset.iterdir()} == expected.keys(), 'Неверный набор размеров иконки')
        for name, pixels in expected.items():
            header = (iconset / name).read_bytes()[:24]
            size = pixels.to_bytes(4, 'big')
            require(header[:8] == b'\x89PNG\r\n\x1a\n' and header[16:24] == size * 2,
                    f'Неверный размер изображения {name}')


def check_release_version(app, archive, built_info):
    contents = app / 'Contents'
    info = plistlib.loads((contents / 'Info.plist').read_bytes())
    version = info['CFBundleShortVersionString']
    build_number = info['CFBundleVersion']
    require([version, build_number] == (ROOT / 'VERSION').read_text().split(),
            'Версия в Info.plist расходится с VERSION')
    require(version == built_info['CFBundleShortVersionString'] and build_number == built_info['CFBundleVersion'],
            'Версии в собранном и распакованном Info.plist расходятся')
    require(archive.name == f'Trace-{version}-{platform.machine()}.zip',
            'Версия в имени архива и Info.plist расходится')
    with tempfile.TemporaryDirectory(prefix='trace-release-version-') as temporary:
        home = Path(temporary)
        env = dict(HOME=str(home), CFFIXED_USER_HOME=str(home), PATH=SYSTEM_PATH, GOTELEMETRY='off',
                   DOCKER_HOST=f'unix://{home / "no-docker.sock"}')
        request = dict(v=1, id='release-version', method='hello', params={})
        process = subprocess.run([contents / 'Helpers/trace-core'], input=json.dumps(request) + '\n',
                                 text=True, capture_output=True, env=env, timeout=10, check=True)
        reply = json.loads(process.stdout)
        hello = reply.get('result', {})
        require(reply.get('v') == 1 and reply.get('id') == request['id'] and reply.get('ok') is True
                and hello.get('protocol') == 1 and hello.get('profile') == 'prod',
                'Встроенный helper не подтвердил выпускной профиль и протокол')
        require(hello.get('build') == version, 'Версии helper и Info.plist расходятся')
        require(not list(home.iterdir()), 'Запрос версии создал файлы профиля')


def unpack_release(root):
    built = ROOT / 'build/release/Trace.app'
    built_info = plistlib.loads((built / 'Contents/Info.plist').read_bytes())
    version = built_info['CFBundleShortVersionString']
    require(any(item['UTTypeIdentifier'] == 'local.trace.backup' and
                'tracebackup' in item['UTTypeTagSpecification']['public.filename-extension']
                for item in built_info.get('UTExportedTypeDeclarations', [])),
            'В приложении отсутствует тип файла Trace Backup')
    source = built.parent / f'Trace-{version}-{platform.machine()}.zip'
    require(source.is_file(), 'Архив отсутствует после task release')
    archive = root / source.name
    shutil.copyfile(source, archive)
    kit = root / 'Standalone distribution with spaces'
    kit.mkdir()
    with zipfile.ZipFile(archive) as release:
        entries = release.namelist()
        require(len(entries) == len(EXPECTED) and set(entries) == EXPECTED, 'Лишние или отсутствующие файлы в архиве')
        for name in IMPORT_KIT:
            payload = release.read(f'Trace.app/Contents/Resources/ImportKit/{name}')
            require(payload == (ROOT / name).read_bytes(), f'Встроенный ресурс {name} расходится с исходником')
        for name in entries:
            payload = release.read(name)
            for path in (Path.home(), ROOT):
                require(os.fsencode(path) not in payload, 'Архив содержит машинный абсолютный путь')
            if name.endswith(('/Trace', '/trace-core')):
                require(not any(item in payload for item in (
                    b'DeveloperSettings', b'DeveloperDiagnostics', b'dev.diagnostics',
                    b'dev.clearDemo', b'dev.seed', b'ReleaseSmokeModel', b'TRACE_TEST_HOME',
                )), 'Архив содержит dev или тестовый код')
            else:
                require(not re.search(rb'(?<![0-9a-f])[0-9a-f]{64}(?![0-9a-f])',
                                     payload) or name.endswith('registry.json'),
                        'Текстовый файл может содержать локальный секрет')
    subprocess.run(['/usr/bin/ditto', '-x', '-k', archive, kit], check=True, timeout=30)
    app = kit / 'Trace.app'
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', app], check=True, timeout=20)
    pg = app / 'Contents/Resources/Postgres'
    subprocess.run(['/usr/bin/codesign', '--verify', '--strict', *(pg / name for name in PG_BINARIES)],
                   check=True, timeout=20)
    for binary in ('postgres', 'psql', 'pg_dump', 'pg_restore'):
        version_out = subprocess.check_output([pg / 'bin' / binary, '--version'], text=True, timeout=10,
                                              env={'PATH': SYSTEM_PATH, 'HOME': str(root)})
        require('(PostgreSQL) 17.' in version_out, 'Встроенное хранилище требует PostgreSQL 17')
    check_release_version(app, archive, built_info)
    check_app_icon(app)
    for binary in ('Contents/MacOS/Trace', 'Contents/Helpers/trace-core'):
        result = subprocess.check_output(['/usr/bin/lipo', '-archs', app / binary], text=True, timeout=10)
        require(result.strip() == platform.machine(), 'Архитектура бинарника и комплекта расходится')
    return kit, archive


def launch_release(kit, root):
    probe = root / 'release-launch'
    subprocess.run(['xcrun', 'swiftc', '-parse-as-library',
                    ROOT / 'tests/acceptance/support/ReleaseLaunch.swift', '-o', probe],
                   check=True, timeout=90)
    with tempfile.TemporaryDirectory(prefix='trace-release-launch-') as temporary:
        home = Path(temporary).resolve()
        profile = home / 'Library/Application Support/Trace'
        profile.mkdir(parents=True)
        subprocess.run([probe, kit / 'Trace.app', home], cwd=kit, check=True, timeout=50,
                       env=dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), PATH=SYSTEM_PATH))
        require({file.name for file in profile.iterdir()} == {'Native'}
                and (profile / 'Native/active.json').is_file()
                and not (profile / 'Native/pg17/postmaster.pid').exists(),
                'Запуск без Docker должен создать только встроенную базу и завершить её процесс')


@contextlib.contextmanager
def hold_dump_lock(db, cluster):
    env = dict(os.environ, TRACE_PORT=str(cluster.port), TRACE_ADMIN_FILE=str(cluster.admin))
    command = ['docker', 'compose', '--project-name', cluster.project, '-f', db.ROOT / 'infra/compose.yaml',
               'exec', '-T', 'db', 'psql', '-X', '-qAt', '-v', 'ON_ERROR_STOP=1', '-U', 'trace_app',
               '-d', cluster.state()['database']]
    with subprocess.Popen(command, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as process:
        try:
            process.stdin.write(b"BEGIN; LOCK TABLE entries IN ACCESS EXCLUSIVE MODE; SELECT 'locked';\n")
            process.stdin.flush()
            with selectors.DefaultSelector() as selector:
                selector.register(process.stdout, selectors.EVENT_READ)
                require(selector.select(15) and process.stdout.readline().strip() == b'locked',
                        'Не получена блокировка для отмены активного дампа')
            yield
        finally:
            with contextlib.suppress(BrokenPipeError):
                process.stdin.close()
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=8)
        require(process.returncode == 0, 'Не закрыт временный сеанс блокировки')


def run_smoke_process(app, root, env, *, launch_wait=5):
    command = [app / 'Contents/MacOS/Trace', '--release-check', root]
    deadline = time.monotonic() + 105
    with subprocess.Popen(command, env=env) as process:
        try:
            try:
                process.wait(timeout=launch_wait)
            except subprocess.TimeoutExpired:
                # Direct exec preserves the isolated environment and the child's exit code.
                # AppKit can finish launching without presenting the first SwiftUI scene.
                # Send a reopen event only before the UI harness has started, never replay it.
                if not (root / 'ui-pid').exists() and process.poll() is None:
                    print('Requesting initial smoke window via LaunchServices', flush=True)
                    subprocess.run(['/usr/bin/open', '-a', app], check=True, timeout=5)
                process.wait(timeout=max(0, deadline - time.monotonic()))
        except BaseException:
            process.kill()
            raise
        if (root / 'ui-pid').exists():
            require(int((root / 'ui-pid').read_text()) == process.pid, 'UI запущен другим процессом')
        return subprocess.CompletedProcess(command, process.returncode)


def launch_smoke(app, cluster, files, phase, host, artifacts):
    with tempfile.TemporaryDirectory(prefix='trace-release-ui-') as temporary:
        root = Path(temporary).resolve()
        home = root / 'Home'
        home.mkdir()
        (root / 'Docker').mkdir()
        (root / 'fixture.json').write_text(json.dumps(dict(
            phase=phase, home=str(cluster.home.resolve()), port=cluster.port,
            project=cluster.project, files=str(files.resolve()),
        )))
        env = dict(HOME=str(home), CFFIXED_USER_HOME=str(home), PATH=SYSTEM_PATH, DOCKER_HOST=host,
                   TMPDIR=str(root.parent))
        process = run_smoke_process(app, root, env)
        report = root / 'ui-result.json'
        if artifacts:
            target = artifacts / phase
            target.mkdir(parents=True, exist_ok=True)
            for output in [report, root / 'accessibility.txt', *sorted(root.glob('*.png'))]:
                if output.is_file():
                    shutil.copyfile(output, target / output.name)
        require(report.is_file(), f'Запуск {phase} не записал результат, код {process.returncode}')
        result = json.loads(report.read_text())
        require(result.get('ok') is True and result.get('profile') == 'test',
                f'UI этап {phase}: {result.get("check", "unknown")}, код {process.returncode}')
        process.check_returncode()
        require(exited(int((root / 'ui-pid').read_text())) and exited(result['helperPID']),
                f'Не завершились приложение или helper: {phase}')
        images = list(root.glob('*.png'))
        require(images, f'Нет снимка окна: {phase}')
        for image in images:
            if phase in ('layout', 'usability', 'macos-layout', 'focus-markdown') and image.name.startswith('quick-entry-'):
                png(image, min_size=(430, 240))
            else:
                png(image)
        return result['snapshot']


def signed_smoke(*, built):
    if not built:
        subprocess.run(['bash', 'scripts/build.sh', 'smoke'], cwd=ROOT,
                       env=dict(os.environ, GOTELEMETRY='off'), check=True, timeout=210)
    app = ROOT / 'build/smoke/Trace Smoke.app'
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', app], check=True, timeout=20)
    return app


def run(artifacts, *, built=False):
    os.umask(0o077)
    host = local_docker()
    if artifacts is not None:
        artifacts = artifacts.resolve()
        artifacts.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='trace-core-test-') as temporary, contextlib.ExitStack() as stack:
        root = Path(temporary).resolve()
        kit, archive = unpack_release(root)
        launch_release(kit, root)
        app = signed_smoke(built=built)
        check_app_icon(app)

        release_app = kit / 'Trace.app'
        import_kit = release_app / 'Contents/Resources/ImportKit'
        sys.path.insert(0, str(import_kit / 'scripts'))
        previous = sys.dont_write_bytecode
        try:
            sys.dont_write_bytecode = True
            import db
        finally:
            sys.dont_write_bytecode = previous
            sys.path.pop(0)
        for module in (db, db.automatic_backup, db.storage_migrations):
            require(Path(module.__file__).parent == import_kit / 'scripts',
                    f'Модуль {module.__name__} загружен вне подписанного ImportKit')
        require(db.ROOT == import_kit, 'Bootstrap не использует распакованный ImportKit')
        setup = runpy.run_path(str(ROOT / 'tests/roundtrip.py'))

        def new_cluster(name, *, excluded_port=None):
            cluster = db.Cluster('test', root / name)
            while cluster.port == excluded_port:
                cluster = db.Cluster('test', root / name)
            stack.callback(setup['dispose_and_check'], cluster)
            db.main(['up'], cluster_factory=lambda _: cluster)
            (cluster.home / '.trace-test').write_text(f'Trace test profile\n{cluster.port}\n')
            return cluster

        files = root / 'Fixture files'
        files.mkdir()
        exports = files / 'Exports'
        exports.mkdir()
        attached = files / 'Synthetic attachment.txt'
        attached.write_bytes(b'Trace 10 synthetic attachment\n')
        (files / 'not-directory').touch()
        (files / 'broken.tracebackup').write_bytes(b'invalid synthetic archive')

        a = new_cluster('A')
        original = launch_smoke(app, a, files, 'source', host, artifacts)
        copy = Path((files / 'export-path.txt').read_text())
        require(copy.parent == exports and copy.is_file(), 'Экспорт не создал согласованный архив')
        metadata = db.unpack(copy, root / 'inspect.dump')
        require(metadata['format'] == 2, 'Ожидалась бинарная копия Trace Backup v2')
        require(metadata['workspace'] == original['workspace'].lower(), 'Архив от другого рабочего пространства')
        a_rows = setup['rows'](a)
        a.compose('stop', 'db')

        b = new_cluster('B', excluded_port=a.port)
        require(b.port != a.port and a.project != b.project, 'Кластеры не изолированы')
        target_before = b.active.read_bytes()
        with hold_dump_lock(db, b):
            launch_smoke(app, b, files, 'cancel', host, artifacts)
        for phase in ('disk', 'docker'):
            launch_smoke(app, b, files, phase, host, artifacts)
        require(list(exports.iterdir()) == [copy] and b.active.read_bytes() == target_before,
                'Отказ изменил активную базу, архив или каталог экспорта')
        restored = launch_smoke(app, b, files, 'destination', host, artifacts)
        reopened = launch_smoke(app, b, files, 'reopen', host, artifacts)
        require(original == restored == reopened and a_rows == setup['rows'](b), 'Данные A и B расходятся')
        require((files / 'Restored attachment.txt').read_bytes() == attached.read_bytes(), 'Вложение изменилось')
        subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', release_app], check=True, timeout=20)

        if artifacts:
            report = dict(architecture=platform.machine(), archive=archive.name,
                          sha256=hashlib.sha256(archive.read_bytes()).hexdigest(), snapshot=original,
                          scenarios=['source', 'cancel', 'disk', 'docker', 'destination', 'reopen'])
            (artifacts / 'report.json').write_text(json.dumps(report, ensure_ascii=False, indent=2) + '\n')
    print('PASS: unpacked release via LaunchServices, UI transfer A → B, errors, rollback and reopen')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--artifacts', type=Path, default=ROOT / 'build/qa/10')
    parser.add_argument('--built', action='store_true', help='Use the already built signed smoke app')
    args = parser.parse_args()
    run(args.artifacts, built=args.built)
